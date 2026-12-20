"""Run hunt once over a blind external set and score it against recorded flag hashes.

    py -3 scripts/run_blind_set.py docs/proof/blind_manifest.json --files DIR

The manifest holds, per file: sha256, event, category, the event's public
flag prefix, and the sha256 of the flag. It holds no flag text, so it is not
an answer sheet. The challenge files are never committed.

Three runs per file, in this order, with no code change between them:

  default   `veilscan hunt FILE`
  deep      `veilscan hunt FILE --deep`
  format    `veilscan hunt FILE --flag-re PREFIX\\{...\\}`, the event's public
            flag format, which any participant knows

A file counts as a hit in a run when the sha256 of a flag that hunt reported
equals the recorded hash. `text` is a weaker mark: the flag's exact text sits
inside a finding, but hunt did not report it as a flag. The release gate
reads the `default` column only.

`--answers FILE` is read after every run has finished. It adds the technique
class and the scope note to the result. It changes no hit or miss.

`--after-burn` is for a second pass over a set that has already been run and
studied. The result says `"blind": false`. It shows what the fixes changed on
those files and is not a blind number.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import platform
import re
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
RUNS = ("default", "deep", "format")


def _sha(text: str) -> str:
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


def _commit() -> str:
    try:
        head = subprocess.run(["git", "rev-parse", "HEAD"], cwd=ROOT, capture_output=True, text=True, check=True).stdout.strip()
        dirty = subprocess.run(["git", "status", "--porcelain", "--", "src"], cwd=ROOT, capture_output=True, text=True).stdout.strip()
        return head + ("+dirty" if dirty else "")
    except Exception:
        return "unknown"


def _format_re(prefix: str) -> str:
    return re.escape(prefix) + r"\{[^\r\n]{1,256}?\}"


def _score(result, want: str, prefix: str) -> dict:
    flag = any(_sha(f) == want for f in result.flags)
    text = flag
    if not text:
        rx = re.compile(_format_re(prefix), re.IGNORECASE)
        for finding in result.findings:
            for blob in (finding.text or "", finding.evidence or ""):
                if any(_sha(m.group(0)) == want for m in rx.finditer(blob)):
                    text = True
    return {
        "hit": flag,
        "text": text,
        "status": result.status(),
        "flags_reported": len(result.flags),
        "hit_count": len(result.hits()),
        "complete": bool(result.complete),
        "elapsed_ms": round(float(result.elapsed_ms), 1),
        "skipped": [f"{row['what']}: {row['why']}" for row in result.budget.get("skipped", [])][:6],
    }


def run(manifest: dict, files: Path) -> dict:
    import veilscan
    from veilscan.hunt.pipeline import hunt_path

    rows = []
    for entry in manifest["files"]:
        path = files / entry["name"]
        row = {k: entry.get(k) for k in ("index", "name", "sha256", "size", "event", "category", "challenge", "flag_prefix")}
        if not path.is_file():
            row["error"] = "file not found"
            rows.append(row)
            continue
        digest = hashlib.sha256(path.read_bytes()).hexdigest()
        if digest != entry["sha256"]:
            row["error"] = f"sha256 mismatch: {digest}"
            rows.append(row)
            continue
        for name in RUNS:
            kw = {"deep": True} if name == "deep" else ({"flag_re": _format_re(entry["flag_prefix"])} if name == "format" else {})
            t0 = time.perf_counter()
            try:
                result = hunt_path(path, **kw)
                row[name] = _score(result, entry["flag_sha256"], entry["flag_prefix"])
                if name == "default":
                    row["kind"] = result.kind
            except Exception as exc:  # a crash is a miss and is recorded
                row[name] = {"hit": False, "text": False, "error": f"{type(exc).__name__}: {exc}"[:200], "elapsed_ms": round((time.perf_counter() - t0) * 1000.0, 1)}
        rows.append(row)
    ran = [r for r in rows if "error" not in r]
    totals = {
        name: {
            "hit": sum(1 for r in ran if r[name]["hit"]),
            "text_only": sum(1 for r in ran if r[name]["text"] and not r[name]["hit"]),
            "n": len(ran),
        }
        for name in RUNS
    }
    return {
        "schema_version": 1,
        "engine_version": veilscan.__version__,
        "engine_commit": _commit(),
        "python": platform.python_version(),
        "platform": platform.platform(),
        "manifest_curated_on": manifest.get("curated_on"),
        "curator": manifest.get("curator"),
        "n": len(rows),
        "ran": len(ran),
        "totals": totals,
        "files": rows,
    }


def add_answers(report: dict, answers_path: Path) -> None:
    """Technique class and scope, from the curator's private sheet. Read after the runs."""
    doc = json.loads(answers_path.read_text(encoding="utf-8"))
    entries = doc.get("files") or doc.get("answers") or doc
    if isinstance(entries, dict):
        entries = [dict(v, index=int(k)) if isinstance(v, dict) else {"index": int(k)} for k, v in entries.items() if str(k).isdigit()]
    by_index = {int(e["index"]): e for e in entries if isinstance(e, dict) and "index" in e}
    for row in report["files"]:
        entry = by_index.get(int(row["index"]))
        if not entry:
            continue
        for key, value in entry.items():
            low = key.lower()
            if "technique" in low:
                row["technique"] = value
            elif "need" in low or "require" in low or "password" in low or "tool" in low:
                row.setdefault("needs", {})[key] = value
            elif "url" in low or "source" in low:
                row["solution_source"] = value


def render(report: dict) -> str:
    t = report["totals"]
    lines = [
        f"Blind set: n={report['n']}, engine {report['engine_version']} at {report['engine_commit'][:12]}.",
        f"default: {t['default']['hit']} of {t['default']['n']}  deep: {t['deep']['hit']} of {t['deep']['n']}  "
        f"with the public flag format: {t['format']['hit']} of {t['format']['n']}",
        "",
        "| # | File | Kind | default | deep | format | default s | deep s |",
        "|---|------|------|---------|------|--------|-----------|--------|",
    ]

    def mark(cell: dict) -> str:
        if cell.get("error"):
            return "error"
        return "hit" if cell["hit"] else ("text" if cell["text"] else "miss")

    for row in report["files"]:
        if "error" in row:
            lines.append(f"| {row['index']} | {row['name']} | - | {row['error']} | | | | |")
            continue
        lines.append(
            f"| {row['index']} | {row['name']} | {row.get('kind', '-')} | {mark(row['default'])} | {mark(row['deep'])} | "
            f"{mark(row['format'])} | {row['default']['elapsed_ms'] / 1000:.2f} | {row['deep']['elapsed_ms'] / 1000:.2f} |"
        )
    return "\n".join(lines) + "\n"


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("manifest", type=Path)
    ap.add_argument("--files", type=Path, required=True, help="folder that holds the challenge files (never committed)")
    ap.add_argument("--out", type=Path, default=ROOT / "docs" / "proof" / "blind_result.json")
    ap.add_argument("--answers", type=Path, default=None, help="curator's private sheet, read after the runs")
    ap.add_argument("--after-burn", action="store_true", help="a rerun on a spent set; the result is marked as not blind")
    args = ap.parse_args()

    manifest = json.loads(args.manifest.read_text(encoding="utf-8"))
    if args.out.is_file():
        print(f"{args.out} exists. A blind set is run once. Remove the file to run a new set.", file=sys.stderr)
        return 2
    if args.after_burn and args.out.resolve() == (ROOT / "docs" / "proof" / "blind_result.json").resolve():
        print("--after-burn needs its own --out file. The blind result is not overwritten.", file=sys.stderr)
        return 2
    report = run(manifest, args.files)
    report["blind"] = not args.after_burn
    if args.after_burn:
        report["note"] = "Rerun on a spent set after the misses were studied and fixed. Not a blind number."
    if args.answers is not None:
        add_answers(report, args.answers)
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(render(report))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
