"""Folder hunt. One case.json an agent can parse. Not a cloud job.

Files are chosen by their content, not their name. Every file that is seen
gets a row: hunted, skipped with the reason, or failed with the exception
class. Nothing is dropped without a row.
"""

from __future__ import annotations

import hashlib
import json
import time
from pathlib import Path

from veilscan.hunt.budget import HuntBudget, load_hunt_config

CASE_SCHEMA = 2

_HEAD = 64 * 1024
_ROW_STATES = ("flags", "findings", "empty", "skipped", "failed")


def _safe(name: str) -> str:
    cleaned = "".join(ch if ch.isalnum() or ch in ".-_" else "_" for ch in name)
    return cleaned[:80] or "file"


def _looks_like_text(head: bytes) -> bool:
    """True for plain text: UTF-8 or BOM-marked UTF-16, and nearly all printable."""
    if not head:
        return False
    if head[:2] in (b"\xff\xfe", b"\xfe\xff"):
        try:
            text = head[: len(head) // 2 * 2].decode("utf-16")
        except UnicodeDecodeError:
            return False
    else:
        if b"\x00" in head:
            return False
        try:
            text = head.decode("utf-8")
        except UnicodeDecodeError as exc:
            # A multi-byte character cut by the head read is still text.
            if exc.start < len(head) - 4:
                return False
            text = head[: exc.start].decode("utf-8", "ignore")
    if not text:
        return False
    ok = sum(1 for ch in text if ch.isprintable() or ch in "\t\n\r\f")
    return ok >= len(text) * 0.95


def _digest(path: Path) -> str:
    sha = hashlib.sha256()
    with path.open("rb") as fh:
        for block in iter(lambda: fh.read(1 << 20), b""):
            sha.update(block)
    return sha.hexdigest()


def _base_row(path: Path, rel: str) -> dict:
    return {
        "path": str(path),
        "name": path.name,
        "rel": rel,
        "sha256": None,
        "kind": None,
        "size": None,
        "status": "skipped",
        "summary": "",
        "hit_count": 0,
        "info_count": 0,
        "flags": [],
        "elapsed_ms": 0.0,
        "complete": True,
        "duplicate_of": None,
    }


def _skip(row: dict, reason: str) -> dict:
    row["status"] = "skipped"
    row["reason"] = reason
    row["summary"] = f"skipped: {reason}"
    return row


def _hunt_one(job: dict) -> dict:
    """Hunt one file. Runs in the parent or in a pool worker. Never raises."""
    from veilscan.hunt.pipeline import hunt_path

    row = job["row"]
    t0 = time.perf_counter()
    try:
        budget = HuntBudget(**job["limits"])
        result = hunt_path(
            job["path"],
            out_dir=Path(job["out"]) if job["out"] else None,
            flag_re=job["flag_re"],
            deep=job["deep"],
            wordlist=Path(job["wordlist"]) if job["wordlist"] else None,
            budget=budget,
        )
    except Exception as exc:  # noqa: BLE001 - one file failing never ends the run
        row["status"] = "failed"
        row["error"] = f"{type(exc).__name__}: {exc}"[:300]
        row["summary"] = f"failed: {type(exc).__name__}"
        row["complete"] = False
        row["elapsed_ms"] = round((time.perf_counter() - t0) * 1000.0, 1)
        return row
    row["kind"] = result.kind
    row["size"] = result.size
    row["status"] = result.status()
    row["summary"] = result.summary()
    row["hit_count"] = len(result.hits())
    row["info_count"] = len(result.infos())
    row["flags"] = list(result.flags)
    row["elapsed_ms"] = round(float(result.elapsed_ms), 1)
    row["complete"] = bool(result.complete)
    if job["out"]:
        row["out"] = Path(job["out"]).name
    return row


def hunt_case(
    folder: str | Path,
    *,
    out_dir: Path | None = None,
    flag_re: str | None = None,
    deep: bool = False,
    wordlist: Path | None = None,
    budget: HuntBudget | None = None,
    workers: int = 1,
    include_text: bool = False,
    max_files: int | None = None,
) -> dict:
    from veilscan.decode.container import sniff_kind

    t0 = time.perf_counter()
    root = Path(folder)
    dest = Path(out_dir) if out_dir else None
    if dest is not None:
        dest.mkdir(parents=True, exist_ok=True)
    caps = load_hunt_config()["case"]
    file_cap = int(max_files if max_files is not None else caps["max_files"])
    size_cap = int(caps["max_file_bytes"])
    limits = (budget if budget is not None else HuntBudget.load()).limits()

    rows: list[dict] = []
    jobs: list[dict] = []
    first_by_sha: dict[str, dict] = {}
    notes: list[str] = []
    chosen = 0
    dest_abs = dest.resolve() if dest is not None else None

    for path in sorted(root.rglob("*")):
        try:
            if not path.is_file():
                continue
        except OSError:
            continue
        if dest_abs is not None and dest_abs in path.resolve().parents:
            continue  # this run's own output
        try:
            rel = path.relative_to(root).as_posix()
        except ValueError:
            rel = path.name
        row = _base_row(path, rel)
        rows.append(row)
        if path.name.startswith("."):
            _skip(row, "hidden file")
            continue
        try:
            size = path.stat().st_size
            row["size"] = size
            if size <= 0:
                _skip(row, "empty file")
                continue
            if size > size_cap:
                _skip(row, f"size {size} is over the case cap {size_cap}")
                continue
            with path.open("rb") as fh:
                head = fh.read(_HEAD)
        except OSError as exc:
            row["status"] = "failed"
            row["error"] = f"{type(exc).__name__}: {exc}"[:300]
            row["summary"] = f"failed: {type(exc).__name__}"
            row["complete"] = False
            continue
        kind = sniff_kind(head)
        row["kind"] = kind
        if kind == "unknown" and not include_text and _looks_like_text(head):
            row["kind"] = "text"
            _skip(row, "plain text; --include-text hunts it")
            continue
        if chosen >= file_cap:
            _skip(row, f"file cap {file_cap} reached")
            continue
        try:
            sha = _digest(path)
        except OSError as exc:
            row["status"] = "failed"
            row["error"] = f"{type(exc).__name__}: {exc}"[:300]
            row["summary"] = f"failed: {type(exc).__name__}"
            row["complete"] = False
            continue
        row["sha256"] = sha
        if sha in first_by_sha:
            row["duplicate_of"] = first_by_sha[sha]["rel"]
            continue  # filled from the first copy once it is hunted
        first_by_sha[sha] = row
        chosen += 1
        file_out = None
        if dest is not None:
            # The hash prefix keeps equal stems in different folders apart.
            file_out = str(dest / f"{_safe(path.stem)}-{sha[:8]}")
        jobs.append(
            {
                "row": row,
                "path": str(path),
                "out": file_out,
                "flag_re": flag_re,
                "deep": deep,
                "wordlist": str(wordlist) if wordlist else None,
                "limits": limits,
            }
        )

    jsonl = (dest / "case.jsonl").open("w", encoding="utf-8") if dest is not None else None
    try:
        def done(job: dict, filled: dict) -> None:
            job["row"].update(filled)
            if jsonl is not None:
                jsonl.write(json.dumps(job["row"]) + "\n")
                jsonl.flush()

        if workers > 1 and len(jobs) > 1:
            import multiprocessing
            from concurrent.futures import ProcessPoolExecutor, as_completed

            # spawn on every platform: a forked worker inherits OpenCV and
            # BLAS threads in an undefined state.
            context = multiprocessing.get_context("spawn")
            with ProcessPoolExecutor(max_workers=min(workers, len(jobs)), mp_context=context) as pool:
                pending = {pool.submit(_hunt_one, job): job for job in jobs}
                for future in as_completed(pending):
                    job = pending[future]
                    try:
                        filled = future.result()
                    except Exception as exc:  # noqa: BLE001 - a worker that died
                        filled = dict(job["row"])
                        filled["status"] = "failed"
                        filled["error"] = f"{type(exc).__name__}: {exc}"[:300]
                        filled["summary"] = f"failed: {type(exc).__name__}"
                        filled["complete"] = False
                    done(job, filled)
        else:
            for job in jobs:
                done(job, _hunt_one(job))

        for row in rows:
            if row["duplicate_of"] is None or row["status"] == "failed":
                continue
            first = first_by_sha[row["sha256"]]
            for key in ("kind", "status", "hit_count", "info_count", "complete"):
                row[key] = first[key]
            row["flags"] = list(first["flags"])
            row["summary"] = f"same content as {first['rel']}: {first['summary']}"
            if jsonl is not None:
                jsonl.write(json.dumps(row) + "\n")
        if jsonl is not None:
            for row in rows:
                if row["status"] == "skipped" or (row["status"] == "failed" and row["sha256"] is None):
                    jsonl.write(json.dumps(row) + "\n")
    finally:
        if jsonl is not None:
            jsonl.close()

    flags: list[str] = []
    for row in rows:
        for flag in row["flags"]:
            if flag not in flags:
                flags.append(flag)
    hunted = [r for r in rows if r["status"] in ("flags", "findings", "empty")]
    skipped = [r for r in rows if r["status"] == "skipped"]
    failed = [r for r in rows if r["status"] == "failed"]
    duplicates = [r for r in rows if r["duplicate_of"]]
    for row in skipped:
        notes.append(f"skip {row['rel']}: {row['reason']}")
    for row in failed:
        notes.append(f"failed {row['rel']}: {row.get('error', '')}")
    incomplete = [r["rel"] for r in hunted if not r["complete"]]
    if incomplete:
        notes.append(f"{len(incomplete)} files hit a budget cap; see each findings.json for the skipped steps")
    status = "flags" if flags else ("findings" if any(r["status"] == "findings" for r in hunted) else "empty")
    report = {
        "schema_version": CASE_SCHEMA,
        "path": str(root),
        "status": status,
        "file_count": len(hunted),
        "seen_count": len(rows),
        "skipped_count": len(skipped),
        "failed_count": len(failed),
        "duplicate_count": len(duplicates),
        "complete": not failed and not incomplete and not any("file cap" in r.get("reason", "") for r in skipped),
        "flag_count": len(flags),
        "flags": flags,
        "summary": _summary(flags, hunted, skipped, failed),
        "elapsed_ms": round((time.perf_counter() - t0) * 1000.0, 1),
        "workers": int(max(1, workers)),
        "budget": limits,
        "notes": notes[:200],
        "files": rows,
    }
    if dest is not None:
        (dest / "case.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
        lines = [
            f"VeilScan case  files={len(hunted)}  flags={len(flags)}  skipped={len(skipped)}  failed={len(failed)}",
            f"flags: {', '.join(flags) if flags else '(none)'}",
            "",
        ]
        for row in rows:
            lines.append(f"[{row['status']}] {row['rel']}  {row['summary']}")
        (dest / "case.txt").write_text("\n".join(lines) + "\n", encoding="utf-8")
    return report


def _summary(flags: list[str], hunted: list[dict], skipped: list[dict], failed: list[dict]) -> str:
    tail = ""
    if skipped:
        tail += f"  {len(skipped)} skipped"
    if failed:
        tail += f"  {len(failed)} failed"
    if flags:
        head = f"1 flag  {flags[0]}" if len(flags) == 1 else f"{len(flags)} flags  {flags[0]}"
        return head + tail
    if hunted:
        return f"{len(hunted)} files  no FLAG{{}}" + tail
    return "no files" + tail
