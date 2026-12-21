"""Compare the Swift engine with the Python engine, file by file.

    cd ios/VeilScanCore && swift build -c release --product veilscan-swift
    python ios/scripts/cross_check.py --swift ios/VeilScanCore/.build/release/veilscan-swift

Both engines read the same inputs: `examples/`, `tests/vectors/decode/`, and the
hunt gym (a positive corpus where every file hides a known flag, and a negative
corpus of clean files). The Python engine runs in this process; the Swift engine
runs through its command line tool, which prints the same JSON reports.

What has to hold
    decode  identical reports, and every row of tests/vectors/decode/manifest.json
    scan    the same Present or Clean verdict, scores within --tolerance
    hunt    the same flags, status, completeness, and findings
    gym     every required flag found by the Swift engine, none on clean files
    case    the same status, flags, and per-file rows

The gym numbers printed here describe the Swift port. They are not the numbers
of docs/RESULTS_v3.0.md and are not merged with any blind-set result.
"""

from __future__ import annotations

import argparse
import json
import math
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "src"))

IMAGE_SUFFIXES = {".png", ".jpg", ".jpeg", ".bmp", ".gif", ".webp", ".tif", ".tiff"}

# Fields that depend on the clock or on where the file sits on disk.
VOLATILE = {"elapsed_ms", "wall_ms", "path", "root", "ckpt", "workers", "hunt_ms", "peak_rss_mib"}


def swift_json(swift: Path, args: list[str], timeout: float = 600.0):
    proc = subprocess.run([str(swift), *args], capture_output=True, text=True, timeout=timeout)
    if proc.returncode != 0:
        return None, (proc.stderr.strip() or proc.stdout.strip() or f"exit {proc.returncode}")
    try:
        return json.loads(proc.stdout), None
    except json.JSONDecodeError as exc:
        return None, f"not JSON: {exc}"


def strip(value):
    """Drop volatile fields, recursively."""
    if isinstance(value, dict):
        return {k: strip(v) for k, v in value.items() if k not in VOLATILE}
    if isinstance(value, list):
        return [strip(v) for v in value]
    return value


def differences(a, b, tol: float, path: str = "") -> list[str]:
    """Paths where two JSON values differ. Numbers match within `tol`."""
    if isinstance(a, bool) or isinstance(b, bool):
        return [] if a is b else [f"{path}: {a!r} != {b!r}"]
    if isinstance(a, (int, float)) and isinstance(b, (int, float)):
        if math.isnan(float(a)) and math.isnan(float(b)):
            return []
        return [] if abs(float(a) - float(b)) <= tol else [f"{path}: {a!r} != {b!r}"]
    if isinstance(a, dict) and isinstance(b, dict):
        out: list[str] = []
        for key in sorted(set(a) | set(b)):
            if key not in a or key not in b:
                out.append(f"{path}/{key}: only in {'python' if key in a else 'swift'}")
            else:
                out += differences(a[key], b[key], tol, f"{path}/{key}")
        return out
    if isinstance(a, list) and isinstance(b, list):
        if len(a) != len(b):
            return [f"{path}: length {len(a)} != {len(b)}"]
        out = []
        for i, (x, y) in enumerate(zip(a, b)):
            out += differences(x, y, tol, f"{path}[{i}]")
        return out
    return [] if a == b else [f"{path}: {a!r} != {b!r}"]


class Tally:
    def __init__(self, name: str) -> None:
        self.name = name
        self.files = 0
        self.exact = 0
        self.failures: list[str] = []
        self.notes: list[str] = []

    def fail(self, text: str) -> None:
        self.failures.append(text)

    def note(self, text: str) -> None:
        self.notes.append(text)

    def line(self) -> str:
        state = "ok" if not self.failures else f"{len(self.failures)} FAILED"
        return f"{self.name:8} files {self.files:4}  identical reports {self.exact:4}  {state}"


def vector_files() -> list[Path]:
    folder = ROOT / "tests" / "vectors" / "decode"
    manifest = json.loads((folder / "manifest.json").read_text(encoding="utf-8"))
    names = [row["name"] for row in manifest["vectors"]] + [row["name"] for row in manifest.get("clean", [])]
    files = [ROOT / "examples" / "specimen-hello.png"]
    files += [folder / name for name in dict.fromkeys(names)]
    return [p for p in files if p.is_file()]


def check_decode(swift: Path, files: list[Path]) -> Tally:
    from veilscan.decode import decode_path

    tally = Tally("decode")
    folder = ROOT / "tests" / "vectors" / "decode"
    manifest = json.loads((folder / "manifest.json").read_text(encoding="utf-8"))
    expected = {row["name"]: row for row in manifest["vectors"]}
    for row in manifest.get("clean", []):
        expected[row["name"]] = {"found": False}
    for path in files:
        tally.files += 1
        ref = strip(decode_path(path).to_json())
        got, err = swift_json(swift, ["decode", str(path)])
        if got is None:
            tally.fail(f"{path.name}: swift decode failed: {err}")
            continue
        got = strip(got)
        diff = differences(ref, got, 1e-9)
        if not diff:
            tally.exact += 1
        else:
            tally.fail(f"{path.name}: {diff[0]} ({len(diff)} differences)")
        rel = path.relative_to(folder).as_posix() if folder in path.parents else path.name
        want = expected.get(rel)
        if want:
            for key in ("found", "text", "family", "layout"):
                if key in want and got.get(key) != want[key]:
                    tally.fail(f"{path.name}: manifest {key} {want[key]!r}, swift {got.get(key)!r}")
    return tally


def check_scan(swift: Path, files: list[Path], tol: float) -> Tally:
    from veilscan.api import analyze_path

    tally = Tally("scan")
    worst = 0.0
    text_diffs = 0
    for path in files:
        if path.suffix.lower() not in IMAGE_SUFFIXES:
            continue
        try:
            ref = strip(analyze_path(path).to_json())
        except Exception as exc:  # the reference refuses this file; Swift must refuse it as well
            got, err = swift_json(swift, ["scan", str(path), "--checkpoints", str(ROOT / "checkpoints")])
            if got is not None:
                tally.fail(f"{path.name}: python refused ({exc}) but swift returned a report")
            continue
        tally.files += 1
        got, err = swift_json(swift, ["scan", str(path), "--checkpoints", str(ROOT / "checkpoints")])
        if got is None:
            tally.fail(f"{path.name}: swift scan failed: {err}")
            continue
        got = strip(got)
        if got.get("present") != ref.get("present"):
            tally.fail(f"{path.name}: present {ref.get('present')} (python) vs {got.get('present')} (swift)")
        for key in ("score", "confidence", "uncertainty", "lsb_score", "freq_score", "class_score"):
            gap = abs(float(ref.get(key, 0.0)) - float(got.get(key, 0.0)))
            worst = max(worst, gap)
            if gap > tol:
                tally.fail(f"{path.name}: {key} differs by {gap:.3g}")
        names_ref = [(d["detector"], d["skipped"]) for d in ref["detectors"]]
        names_got = [(d["detector"], d["skipped"]) for d in got["detectors"]]
        if names_ref != names_got:
            tally.fail(f"{path.name}: detector list or skip state differs")
        else:
            for a, b in zip(ref["detectors"], got["detectors"]):
                gap = abs(float(a["score"]) - float(b["score"]))
                worst = max(worst, gap)
                if gap > tol:
                    tally.fail(f"{path.name}: {a['detector']} score differs by {gap:.3g}")
                if a["explanation"] != b["explanation"]:
                    text_diffs += 1
        if not differences(ref, got, 1e-9):
            tally.exact += 1
    tally.note(f"largest score difference {worst:.3g}; detector explanations that differ in a printed digit: {text_diffs}")
    return tally


def finding_key(row: dict) -> tuple:
    return (row.get("tier"), row.get("family"), row.get("method"), row.get("text"))


def compare_hunt(name: str, ref: dict, got: dict, tally: Tally) -> None:
    for key in ("status", "complete", "kind", "size", "sha256"):
        if ref.get(key) != got.get(key):
            tally.fail(f"{name}: {key} {ref.get(key)!r} (python) vs {got.get(key)!r} (swift)")
    if sorted(ref.get("flags", [])) != sorted(got.get("flags", [])):
        tally.fail(f"{name}: flags {ref.get('flags')} (python) vs {got.get('flags')} (swift)")
    a = sorted(map(repr, map(finding_key, ref.get("findings", []))))
    b = sorted(map(repr, map(finding_key, got.get("findings", []))))
    if a != b:
        only_ref = [x for x in a if x not in b][:2]
        only_got = [x for x in b if x not in a][:2]
        tally.fail(f"{name}: findings differ; python only {only_ref}, swift only {only_got}")
    if not differences(ref, got, 1e-6):
        tally.exact += 1


def strip_hunt(report: dict) -> dict:
    out = strip(report)
    spent = out.get("budget", {}).get("spent")
    if isinstance(spent, dict):
        spent.pop("wall_ms", None)
    return out


def check_hunt(swift: Path, files: list[Path], label: str = "hunt", deep: bool = False) -> Tally:
    from veilscan.hunt.pipeline import hunt_path

    tally = Tally(label)
    for path in files:
        tally.files += 1
        ref = strip_hunt(hunt_path(path, deep=deep).to_json())
        got, err = swift_json(swift, ["hunt", str(path)] + (["--deep"] if deep else []))
        if got is None:
            tally.fail(f"{path.name}: swift hunt failed: {err}")
            continue
        compare_hunt(path.name, ref, strip_hunt(got), tally)
    return tally


def check_gym(swift: Path, work: Path) -> tuple[Tally, Tally]:
    from veilscan.hunt.gym import write_gym
    from veilscan.hunt.negatives import write_negatives
    from veilscan.hunt.pipeline import hunt_path

    positives = Tally("gym")
    cases = write_gym(work / "gym")
    required = 0
    found = 0
    for case in cases:
        if case.skipped:
            continue
        positives.files += 1
        ref_result = hunt_path(case.path, wordlist=case.wordlist)
        ref = strip_hunt(ref_result.to_json())
        args = ["hunt", str(case.path)]
        got, err = swift_json(swift, args)
        if got is None:
            positives.fail(f"{case.name}: swift hunt failed: {err}")
            continue
        got = strip_hunt(got)
        hit = case.flag in got.get("flags", []) or any(
            case.flag in (row.get("text") or "") for row in got.get("findings", [])
        )
        ref_hit = case.flag in ref_result.flags or any(case.flag in (f.text or "") for f in ref_result.findings)
        if case.required:
            required += 1
            found += int(hit)
            if not hit:
                positives.fail(f"{case.name}: required flag not found by swift")
        elif ref_hit and not hit:
            positives.note(f"{case.name}: optional flag found by python only")
        if not differences(ref, got, 1e-6):
            positives.exact += 1
        elif case.required and sorted(ref.get("flags", [])) != sorted(got.get("flags", [])):
            positives.fail(f"{case.name}: flags {ref.get('flags')} (python) vs {got.get('flags')} (swift)")
    rate = found / required if required else 1.0
    positives.note(f"swift engine on the gym: required n {required}, found {found}, TPR {rate:.3f}")

    negatives = Tally("clean")
    flagged = 0
    hit_files = 0
    for item in write_negatives(work / "negatives"):
        negatives.files += 1
        ref = strip_hunt(hunt_path(item.path).to_json())
        got, err = swift_json(swift, ["hunt", str(item.path)])
        if got is None:
            negatives.fail(f"{item.name}: swift hunt failed: {err}")
            continue
        got = strip_hunt(got)
        if got.get("flags"):
            flagged += 1
            negatives.fail(f"{item.name}: swift reports flags on a clean file: {got['flags']}")
        if got.get("status") != "empty":
            hit_files += 1
        if got.get("status") != ref.get("status"):
            negatives.fail(f"{item.name}: status {ref.get('status')} (python) vs {got.get('status')} (swift)")
        if not differences(ref, got, 1e-6):
            negatives.exact += 1
    fpr = hit_files / negatives.files if negatives.files else 0.0
    negatives.note(f"swift engine on clean files: n {negatives.files}, flags {flagged}, hit FPR {fpr:.4f}")
    if fpr > 0.02:
        negatives.fail(f"hit false positive rate {fpr:.4f} is above 0.02")
    return positives, negatives


def check_case(swift: Path, folder: Path) -> Tally:
    from veilscan.hunt.case import hunt_case

    tally = Tally("case")
    ref = strip(hunt_case(folder, workers=1))
    got, err = swift_json(swift, ["case", str(folder)], timeout=1800.0)
    tally.files = len(ref.get("files", []))
    if got is None:
        tally.fail(f"swift case failed: {err}")
        return tally
    got = strip(got)
    for key in ("schema_version", "status", "complete", "file_count", "seen_count", "skipped_count",
                "failed_count", "duplicate_count"):
        if ref.get(key) != got.get(key):
            tally.fail(f"{key} {ref.get(key)!r} (python) vs {got.get(key)!r} (swift)")
    if sorted(ref.get("flags", [])) != sorted(got.get("flags", [])):
        tally.fail("flags differ")
    rows_ref = {row["rel"]: row for row in ref.get("files", [])}
    rows_got = {row["rel"]: row for row in got.get("files", [])}
    if list(rows_ref) != list(rows_got):
        tally.fail("file list or order differs")
    for rel, row in rows_ref.items():
        other = rows_got.get(rel)
        if other is None:
            continue
        same = True
        for key in ("status", "sha256", "kind", "size", "hit_count", "info_count", "flags", "reason", "duplicate_of"):
            if row.get(key) != other.get(key):
                same = False
                tally.fail(f"{rel}: {key} {row.get(key)!r} (python) vs {other.get(key)!r} (swift)")
        if same and not differences(row, other, 1e-6):
            tally.exact += 1
    return tally


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--swift", required=True, help="path to the veilscan-swift executable")
    ap.add_argument("--tolerance", type=float, default=1e-4, help="largest allowed scan score difference")
    ap.add_argument("--skip", default="", help="comma separated: decode,scan,hunt,gym,case")
    ap.add_argument("--report", default="", help="write the summary to this JSON file")
    args = ap.parse_args()

    swift = Path(args.swift).resolve()
    if not swift.is_file():
        raise SystemExit(f"{swift} not found; build it with: swift build -c release --product veilscan-swift")
    skip = {s.strip() for s in args.skip.split(",") if s.strip()}
    files = vector_files()
    tallies: list[Tally] = []
    t0 = time.perf_counter()
    if "decode" not in skip:
        tallies.append(check_decode(swift, files))
    if "scan" not in skip:
        tallies.append(check_scan(swift, files, args.tolerance))
    if "hunt" not in skip:
        tallies.append(check_hunt(swift, files))
    with tempfile.TemporaryDirectory(prefix="veilscan-cross-") as tmp:
        if "gym" not in skip:
            tallies.extend(check_gym(swift, Path(tmp)))
        if "case" not in skip:
            tallies.append(check_case(swift, ROOT / "tests" / "vectors" / "decode"))

    failed = False
    for tally in tallies:
        print(tally.line())
        for note in tally.notes:
            print(f"         {note}")
        for text in tally.failures[:25]:
            print(f"         FAIL {text}")
        if len(tally.failures) > 25:
            print(f"         ... and {len(tally.failures) - 25} more")
        failed = failed or bool(tally.failures)
    print(f"elapsed {time.perf_counter() - t0:.1f} s  {'FAILED' if failed else 'OK'}")
    if args.report:
        summary = {
            t.name: {"files": t.files, "identical": t.exact, "failures": t.failures, "notes": t.notes}
            for t in tallies
        }
        Path(args.report).write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
