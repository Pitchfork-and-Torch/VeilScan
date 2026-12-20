"""Hunt latency, hostile-input, and false-positive bench. Writes docs/bench/hunt_latest.md and .json.

    py -3 scripts/bench_hunt.py                # every table
    py -3 scripts/bench_hunt.py --quick        # small mutation run, no 12 MP rows
    py -3 scripts/bench_hunt.py --only latency hostile

Each latency and hostile-input row runs in its own Python process, so the
peak RSS is that file's and not the sum of the run. Covers are synthetic and
seeded. The machine is recorded with the numbers. The bars are the ones in
docs/V3_UPGRADE_PLAN.md section 6: a missed bar is printed as a miss.

Every file this writes is clean or an eval-only plant made in a temp folder.
"""

from __future__ import annotations

import argparse
import gzip
import io
import json
import os
import platform
import statistics
import struct
import subprocess
import sys
import tempfile
import time
import zipfile
import zlib
from pathlib import Path

import numpy as np
from PIL import Image

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "docs" / "bench"
SECTIONS = ("gym", "negatives", "latency", "hostile", "carve", "decode", "mutation")
RASTER_EXT = {".png", ".jpg", ".jpeg", ".bmp", ".gif", ".webp", ".tif", ".tiff"}
MIB = 1024 * 1024

_CHILD = r"""
import json, resource, sys, time
def rss():
    # VmHWM belongs to this process. ru_maxrss is inherited from the parent across exec.
    try:
        for line in open("/proc/self/status"):
            if line.startswith("VmHWM"):
                return int(line.split()[1]) / 1024.0
    except OSError:
        pass
    return resource.getrusage(resource.RUSAGE_SELF).ru_maxrss / 1024.0
mode, path, deep, out = sys.argv[1], sys.argv[2], sys.argv[3] == "1", sys.argv[4]
if mode == "hunt":
    from veilscan.hunt.pipeline import hunt_path
    import veilscan.hunt.passes as passes
    passes.registered()
    import cv2, numpy, PIL.Image
    base = rss()
    t0 = time.perf_counter()
    r = hunt_path(path, deep=deep, out_dir=out or None)
    ms = (time.perf_counter() - t0) * 1000.0
    print(json.dumps({
        "ms": round(ms, 1), "rss_mib": round(rss(), 1), "rss_extra_mib": round(rss() - base, 1),
        "status": r.status(), "complete": r.complete, "flags": r.flags,
        "hits": [f.family + "/" + f.method for f in r.hits()],
        "skipped": r.budget.get("skipped", []),
        "pixel_note": [n for n in r.notes if "pixel" in n.lower()],
    }))
else:
    from veilscan.decode import decode_bytes
    data = open(path, "rb").read()
    base = rss()
    t0 = time.perf_counter()
    r = decode_bytes(data)
    ms = (time.perf_counter() - t0) * 1000.0
    print(json.dumps({"ms": round(ms, 1), "rss_mib": round(rss(), 1), "rss_extra_mib": round(rss() - base, 1), "found": bool(r.found)}))
"""


def _child(mode: str, path: Path, *, deep: bool = False, out: Path | None = None) -> dict:
    t0 = time.perf_counter()
    proc = subprocess.run(
        [sys.executable, "-c", _CHILD, mode, str(path), "1" if deep else "0", str(out) if out else ""],
        capture_output=True,
        text=True,
    )
    wall = (time.perf_counter() - t0) * 1000.0
    if proc.returncode != 0:
        return {"error": proc.stderr.strip().splitlines()[-1] if proc.stderr.strip() else f"exit {proc.returncode}", "process_ms": round(wall, 1)}
    row = json.loads(proc.stdout.strip().splitlines()[-1])
    row["process_ms"] = round(wall, 1)
    return row


def _best(mode: str, path: Path, runs: int, **kw) -> dict:
    """Median time over `runs` fresh processes. RSS is the largest seen."""
    rows = [_child(mode, path, **kw) for _ in range(runs)]
    bad = [r for r in rows if "error" in r]
    if bad:
        return bad[0]
    row = dict(sorted(rows, key=lambda r: r["ms"])[len(rows) // 2])
    row["rss_mib"] = max(r["rss_mib"] for r in rows)
    row["rss_extra_mib"] = max(r["rss_extra_mib"] for r in rows)
    row["ms_all"] = [r["ms"] for r in rows]
    return row


def _machine() -> dict:
    mem_kb = 0
    model = ""
    try:
        for line in Path("/proc/meminfo").read_text().splitlines():
            if line.startswith("MemTotal"):
                mem_kb = int(line.split()[1])
        for line in Path("/proc/cpuinfo").read_text().splitlines():
            if line.startswith("model name"):
                model = line.split(":", 1)[1].strip()
                break
    except OSError:
        pass
    import cv2
    import PIL

    import veilscan

    return {
        "veilscan": veilscan.__version__,
        "python": platform.python_version(),
        "platform": platform.platform(),
        "cpu": model or platform.processor(),
        "cpus": os.cpu_count(),
        "mem_gib": round(mem_kb / MIB, 1) if mem_kb else None,
        "numpy": np.__version__,
        "opencv": cv2.__version__,
        "pillow": PIL.__version__,
    }


def _cover(w: int, h: int, seed: int, style: str) -> np.ndarray:
    from veilscan.generators import synthetic_cover

    return synthetic_cover(h, w, np.random.default_rng(seed), style=style)


def _save(path: Path, rgb: np.ndarray, fmt: str, **kw) -> Path:
    Image.fromarray(rgb).save(path, format=fmt, **kw)
    return path


def _bar(value: float | None, limit: float, unit: str = "") -> dict:
    return {"value": value, "limit": limit, "unit": unit, "ok": value is not None and value <= limit}


# --- sections -------------------------------------------------------------


def bench_gym(tmp: Path) -> dict:
    from veilscan.hunt.gym import run_gym

    r = run_gym(tmp / "gym")
    raster = [
        float(c["elapsed_ms"])
        for c in r["cases"]
        if not c.get("skipped") and Path(c.get("file", "")).suffix.lower() in RASTER_EXT
    ]
    every = [float(c["elapsed_ms"]) for c in r["cases"] if not c.get("skipped")]
    slow = sorted(raster)[int(len(raster) * 0.9) :] if raster else []
    return {
        "n": r["n"],
        "hits": r["hits"],
        "tpr": r["tpr"],
        "required_miss": r["required_miss"],
        "skipped": [c["name"] for c in r["cases"] if c.get("skipped")],
        "wall_ms": r["wall_ms"],
        "hunt_ms": r["hunt_ms"],
        "peak_rss_mib": r.get("peak_rss_mib"),
        "raster_rows": len(raster),
        "raster_median_ms": round(statistics.median(raster), 1) if raster else None,
        "raster_p90_ms": round(slow[0], 1) if slow else None,
        "raster_max_ms": round(max(raster), 1) if raster else None,
        "row_median_ms": round(statistics.median(every), 1) if every else None,
        "row_max_ms": round(max(every), 1) if every else None,
        "bars": {
            "required rows >= 70": {"value": r["n"], "limit": 70, "ok": r["n"] >= 70},
            "required TPR 1.0": {"value": r["tpr"], "limit": 1.0, "ok": r["tpr"] == 1.0},
            "gym wall <= 15 s": _bar(r["wall_ms"] / 1000.0, 15.0, "s"),
            "raster row median <= 0.3 s": _bar(statistics.median(raster) / 1000.0 if raster else None, 0.3, "s"),
        },
    }


def bench_negatives(tmp: Path, n_per_kind: int) -> dict:
    from veilscan.hunt.negatives import run_negatives

    out = {}
    for deep in (False, True):
        r = run_negatives(tmp / ("neg-deep" if deep else "neg"), n_per_kind, deep=deep)
        times = [c["elapsed_ms"] for c in r["cases"]]
        out["deep" if deep else "default"] = {
            "n": r["n"],
            "flag_fp": r["flag_fp"],
            "hit_fp": r["hit_fp"],
            "flag_fpr": r["flag_fpr"],
            "hit_fpr": r["hit_fpr"],
            "by_kind": r["by_kind"],
            "incomplete": sum(1 for c in r["cases"] if not c["complete"]),
            "wall_ms": r["wall_ms"],
            "slowest_ms": max(times) if times else None,
            "false_positives": [{k: c[k] for k in ("name", "status", "flags", "hits")} for c in r["false_positives"]],
        }
    d = out["default"]
    out["bars"] = {
        "n >= 200": {"value": d["n"], "limit": 200, "ok": d["n"] >= 200},
        "flag FPR 0": {"value": d["flag_fp"], "limit": 0, "ok": d["flag_fp"] == 0},
        "hit FPR <= 0.02 (default depth)": _bar(d["hit_fpr"], 0.02),
        "flag FPR 0 with --deep": {"value": out["deep"]["flag_fp"], "limit": 0, "ok": out["deep"]["flag_fp"] == 0},
    }
    return out


def bench_latency(tmp: Path, quick: bool, runs: int) -> dict:
    rows = {}
    small = [
        ("png-1024-photo", _save(tmp / "p1024-photo.png", _cover(1024, 1024, 11, "photo"), "PNG")),
        ("png-1024-sine", _save(tmp / "p1024-sine.png", _cover(1024, 1024, 12, "sine"), "PNG")),
        ("png-1024-texture", _save(tmp / "p1024-texture.png", _cover(1024, 1024, 13, "texture"), "PNG")),
    ]
    for name, path in small:
        rows[name] = _best("hunt", path, runs, out=tmp / f"out-{name}")
    big = []
    if not quick:
        big = [
            ("png-4000x3000-photo", _save(tmp / "p12-photo.png", _cover(4000, 3000, 21, "photo"), "PNG", compress_level=1)),
            ("png-4000x3000-sine", _save(tmp / "p12-sine.png", _cover(4000, 3000, 22, "sine"), "PNG", compress_level=1)),
            ("jpeg-4000x3000-photo", _save(tmp / "j12-photo.jpg", _cover(4000, 3000, 23, "photo"), "JPEG", quality=90)),
            ("jpeg-4000x3000-texture", _save(tmp / "j12-texture.jpg", _cover(4000, 3000, 24, "texture"), "JPEG", quality=90)),
        ]
        for name, path in big:
            rows[name] = _best("hunt", path, max(1, runs - 1), out=tmp / f"out-{name}")
    dec = _save(tmp / "d128.png", _cover(128, 128, 31, "photo"), "PNG")
    rows["decode-png-128"] = _best("decode", dec, runs + 2)
    # The whole command, as a user runs it: interpreter start, imports, decode, report PNG.
    walls = []
    for _ in range(runs + 2):
        t0 = time.perf_counter()
        proc = subprocess.run([sys.executable, "-m", "veilscan", "decode", str(dec)], capture_output=True, text=True)
        walls.append((time.perf_counter() - t0) * 1000.0)
    rows["decode-png-128-command"] = {
        "ms": round(statistics.median(walls), 1),
        "ms_all": [round(w, 1) for w in walls],
        "exit": proc.returncode,
        "found": "FOUND" in proc.stdout,
    }

    def worst(prefix: str, key: str = "ms") -> float | None:
        vals = [r[key] for n, r in rows.items() if n.startswith(prefix) and key in r]
        return max(vals) if vals else None

    bars = {"hunt PNG 1024x1024 <= 3 s": _bar(_s(worst("png-1024")), 3.0, "s")}
    if big:
        bars["hunt PNG 4000x3000 <= 20 s"] = _bar(_s(worst("png-4000")), 20.0, "s")
        bars["hunt PNG 4000x3000 <= 1.5 GiB"] = _bar(_gib(worst("png-4000", "rss_mib")), 1.5, "GiB")
        bars["hunt JPEG 4000x3000 <= 15 s"] = _bar(_s(worst("jpeg-4000")), 15.0, "s")
    bars["decode clean PNG 128x128 <= 1 s, in process"] = _bar(_s(rows["decode-png-128"].get("ms")), 1.0, "s")
    bars["decode clean PNG 128x128 <= 1 s, whole command with report"] = _bar(_s(rows["decode-png-128-command"]["ms"]), 1.0, "s")
    return {"rows": rows, "bars": bars, "runs": runs}


def _s(ms: float | None) -> float | None:
    return None if ms is None else round(ms / 1000.0, 3)


def _gib(mib: float | None) -> float | None:
    return None if mib is None else round(mib / 1024.0, 3)


def _png_chunk(tag: bytes, body: bytes) -> bytes:
    return struct.pack(">I", len(body)) + tag + body + struct.pack(">I", zlib.crc32(tag + body) & 0xFFFFFFFF)


def _before_iend(png: bytes, chunk: bytes) -> bytes:
    at = png.rindex(b"IEND") - 4
    return png[:at] + chunk + png[at:]


def _zeros_deflated(n: int) -> bytes:
    comp = zlib.compressobj(9)
    out = []
    block = b"\x00" * (4 * MIB)
    for _ in range(n // len(block)):
        out.append(comp.compress(block))
    out.append(comp.flush())
    return b"".join(out)


def hostile_files(tmp: Path) -> list[tuple[str, Path, str | None]]:
    """(name, path, flag the pixel passes must still find or None)."""
    from veilscan.hunt.gym import plant_bitplane_qr
    from veilscan.hunt.pdf import assemble_pdf

    flag = "FLAG{pixels-still-run}"
    png = plant_bitplane_qr(_cover(128, 128, 41, "photo"), flag)
    bomb = _zeros_deflated(512 * MIB)
    out: list[tuple[str, Path, str | None]] = []

    def add(name: str, data: bytes, want: str | None = None) -> None:
        path = tmp / name
        path.write_bytes(data)
        out.append((name, path, want))

    buf = io.BytesIO()
    Image.fromarray(_cover(64, 64, 42, "photo")).save(buf, "JPEG", quality=85)
    jpg = buf.getvalue()
    sof = jpg.find(b"\xff\xc0")
    add("jpeg-declares-64x34112.jpg", jpg[: sof + 5] + struct.pack(">H", 34112) + jpg[sof + 7 :])
    add("jpeg-declares-65500x65500.jpg", jpg[: sof + 5] + struct.pack(">HH", 65500, 65500) + jpg[sof + 9 :])
    add("png-ztxt-512mib.png", _before_iend(png, _png_chunk(b"zTXt", b"Comment\x00\x00" + bomb)), flag)
    add("png-itxt-512mib.png", _before_iend(png, _png_chunk(b"iTXt", b"Comment\x00\x01\x00\x00\x00" + bomb)), flag)
    body = struct.pack(">IIBBBBB", 60000, 60000, 8, 2, 0, 0, 0)
    add("png-declares-60000x60000.png", png[:8] + _png_chunk(b"IHDR", body) + png[33:])
    idat = _zeros_deflated(200 * MIB)
    add("png-idat-200mib-surplus.png", png[:33] + _png_chunk(b"IDAT", idat) + png[-12:])

    zb = io.BytesIO()
    with zipfile.ZipFile(zb, "w", zipfile.ZIP_DEFLATED) as zf:
        zf.writestr("big.bin", b"\x00" * (256 * MIB))
    add("zip-256mib-member.zip", zb.getvalue())
    zb = io.BytesIO()
    with zipfile.ZipFile(zb, "w", zipfile.ZIP_DEFLATED) as zf:
        for k in range(5000):
            zf.writestr(f"f{k}.txt", b"line %d\n" % k)
    add("zip-5000-members.zip", zb.getvalue())
    blob = b"plain text at the bottom of the stack\n"
    for k in range(12):
        zb = io.BytesIO()
        with zipfile.ZipFile(zb, "w", zipfile.ZIP_DEFLATED) as zf:
            zf.writestr(f"level{k}.zip" if k else "note.txt", blob)
        blob = zb.getvalue()
    add("zip-nested-12.zip", blob)
    gb = io.BytesIO()
    with gzip.GzipFile(fileobj=gb, mode="wb", mtime=0) as fh:
        fh.write(b"\x00" * (512 * MIB))
    add("gzip-512mib.gz", gb.getvalue())
    stream = b"<< /Length %d /Filter /FlateDecode >>\nstream\n" % len(bomb) + bomb + b"\nendstream"
    objs = [
        b"<< /Type /Catalog /Pages 2 0 R >>",
        b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 144] /Contents 4 0 R >>",
        stream,
    ]
    add("pdf-flate-512mib.pdf", assemble_pdf(objs)[0])
    return out


def bench_hostile(tmp: Path) -> dict:
    rows = {}
    for name, path, want in hostile_files(tmp):
        row = _child("hunt", path)
        row["bytes"] = path.stat().st_size
        if want is not None:
            row["pixel_flag_found"] = want in row.get("flags", [])
        row["budget_note"] = bool(row.get("skipped"))
        rows[name] = row
    j = rows["jpeg-declares-64x34112.jpg"]
    z = rows["png-ztxt-512mib.png"]
    bars = {
        "JPEG declaring 64x34112 <= 2 s": _bar(_s(j.get("ms")), 2.0, "s"),
        "JPEG declaring 64x34112 has a budget note": {"value": j.get("budget_note"), "limit": True, "ok": bool(j.get("budget_note"))},
        "zTXt 512 MiB <= 1 s": _bar(_s(z.get("ms")), 1.0, "s"),
        "zTXt 512 MiB <= 64 MiB extra RSS": _bar(z.get("rss_extra_mib"), 64.0, "MiB"),
        "zTXt 512 MiB pixel passes run": {"value": z.get("pixel_flag_found"), "limit": True, "ok": bool(z.get("pixel_flag_found"))},
        "slowest hostile file <= 2 s": _bar(max(_s(r.get("ms")) or 0.0 for r in rows.values()), 2.0, "s"),
        "every hostile file names its skips": {
            "value": sum(1 for r in rows.values() if r.get("budget_note") or r.get("complete")),
            "limit": len(rows),
            "ok": all(("error" not in r) and (r.get("budget_note") or r.get("complete")) for r in rows.values()),
        },
    }
    return {"rows": rows, "bars": bars}


def bench_budget(tmp: Path) -> dict:
    """A wall budget stops the hunt within one pass of the limit."""
    from veilscan.hunt.budget import HuntBudget
    from veilscan.hunt.pipeline import hunt_path

    path = _save(tmp / "budget-1024.png", _cover(1024, 1024, 51, "sine"), "PNG")
    rows = []
    for wall in (1, 50, 250, 1000):
        r = hunt_path(path, budget=HuntBudget.load(wall_ms=wall))
        rows.append(
            {
                "wall_ms": wall,
                "elapsed_ms": round(r.elapsed_ms, 1),
                "over_ms": round(max(0.0, r.elapsed_ms - wall), 1),
                "complete": r.complete,
                "skipped": [s["what"] for s in r.budget["skipped"]],
            }
        )
    return {"rows": rows}


def bench_carve(tmp: Path) -> dict:
    from veilscan.hunt.pipeline import hunt_bytes

    rows = []
    for seed in (1, 2, 3):
        data = np.random.default_rng(seed).integers(0, 256, size=32 * MIB, dtype=np.uint8).tobytes()
        t0 = time.perf_counter()
        r = hunt_bytes(data)
        rows.append(
            {
                "seed": seed,
                "ms": round((time.perf_counter() - t0) * 1000.0, 1),
                "carve_hits": sum(1 for f in r.hits() if f.family == "carve"),
                "carve_findings": sum(1 for f in r.findings if f.family == "carve"),
                "hits": len(r.hits()),
                "flags": len(r.flags),
                "complete": r.complete,
            }
        )
    worst = max(row["carve_hits"] for row in rows)
    return {"rows": rows, "bars": {"carve hits on 32 MiB random = 0": {"value": worst, "limit": 0, "ok": worst == 0}}}


def bench_decode(n: int) -> dict:
    from veilscan.decode import decode_bytes

    styles = ("sine", "smooth", "texture", "photo")
    false_finds = []
    times = []
    for i in range(n):
        style = styles[i % len(styles)]
        rgb = _cover(128, 128, 7000 + i, style)
        buf = io.BytesIO()
        if i % 5 == 4:
            Image.fromarray(rgb).save(buf, "JPEG", quality=90)
        else:
            Image.fromarray(rgb).save(buf, "PNG")
        t0 = time.perf_counter()
        r = decode_bytes(buf.getvalue())
        times.append((time.perf_counter() - t0) * 1000.0)
        if r.found:
            false_finds.append({"i": i, "style": style, "family": r.family, "text": (r.text or "")[:60]})
    return {
        "n": n,
        "false_finds": len(false_finds),
        "cases": false_finds,
        "median_ms": round(statistics.median(times), 1),
        "max_ms": round(max(times), 1),
        "bars": {f"decode false finds 0 of {n}": {"value": len(false_finds), "limit": 0, "ok": not false_finds and n >= 200}},
    }


def bench_mutation(tmp: Path, n: int) -> dict:
    from veilscan.hunt.gym import write_gym
    from veilscan.hunt.mutation import run_mutations

    seeds = tmp / "mutation-seeds"
    write_gym(seeds)
    devnull = os.open(os.devnull, os.O_WRONLY)
    saved = os.dup(2)
    os.dup2(devnull, 2)  # libjpeg prints a line per damaged file
    try:
        r = run_mutations(seeds, n)
    finally:
        os.dup2(saved, 2)
        os.close(devnull)
        os.close(saved)
    r["bars"] = {
        "mutation n >= 2000": {"value": r["n"], "limit": 2000, "ok": r["n"] >= 2000},
        "unhandled exceptions 0": {"value": r["unhandled"] + r["pass_errors"], "limit": 0, "ok": r["unhandled"] + r["pass_errors"] == 0},
        "runs over budget 0": {"value": r["over_budget"], "limit": 0, "ok": r["over_budget"] == 0},
    }
    return r


# --- report ---------------------------------------------------------------


def _fmt(v) -> str:
    if v is None:
        return "-"
    if isinstance(v, bool):
        return "yes" if v else "no"
    if isinstance(v, float):
        return f"{v:.3f}".rstrip("0").rstrip(".") if abs(v) < 100 else f"{v:.1f}"
    return str(v)


def render(report: dict) -> str:
    m = report["machine"]
    lines = [
        "# Hunt bench",
        "",
        f"VeilScan {m['veilscan']}. Written by `scripts/bench_hunt.py`. Synthetic seeded covers.",
        "",
        f"Machine: {m['cpus']} CPUs ({m['cpu']}), {m['mem_gib']} GiB RAM, {m['platform']}, "
        f"Python {m['python']}, numpy {m['numpy']}, OpenCV {m['opencv']}, Pillow {m['pillow']}.",
        "",
        "## Bars",
        "",
        "| Bar | Measured | Limit | Result |",
        "|-----|----------|-------|--------|",
    ]
    for section in SECTIONS:
        for name, bar in (report.get(section) or {}).get("bars", {}).items():
            unit = f" {bar['unit']}" if bar.get("unit") else ""
            lines.append(f"| {name} | {_fmt(bar['value'])}{unit} | {_fmt(bar['limit'])}{unit} | {'pass' if bar['ok'] else 'MISS'} |")
    if "gym" in report:
        g = report["gym"]
        lines += [
            "",
            "## Gym",
            "",
            f"Required rows {g['n']}, hits {g['hits']}, TPR {g['tpr']:.3f}. Wall {g['wall_ms'] / 1000:.1f} s, "
            f"hunt time {g['hunt_ms'] / 1000:.1f} s, peak RSS {_fmt(g['peak_rss_mib'])} MiB.",
            f"Raster rows {g['raster_rows']}, median {_fmt(g['raster_median_ms'])} ms, 90th percentile "
            f"{_fmt(g['raster_p90_ms'])} ms, slowest {_fmt(g['raster_max_ms'])} ms. All rows median "
            f"{_fmt(g['row_median_ms'])} ms, slowest {_fmt(g['row_max_ms'])} ms.",
        ]
        if g["required_miss"]:
            lines.append(f"Required misses: {', '.join(g['required_miss'])}.")
        if g["skipped"]:
            lines.append(f"Skipped (optional tool or extra missing): {', '.join(g['skipped'])}.")
    if "negatives" in report:
        lines += ["", "## Negative set (clean files)", "", "| Depth | n | Files with a flag | Files with a hit | Incomplete | Wall s | Slowest ms |", "|-------|---|-------------------|------------------|------------|--------|------------|"]
        for depth in ("default", "deep"):
            d = report["negatives"][depth]
            lines.append(f"| {depth} | {d['n']} | {d['flag_fp']} | {d['hit_fp']} | {d['incomplete']} | {d['wall_ms'] / 1000:.1f} | {_fmt(d['slowest_ms'])} |")
        kinds = report["negatives"]["default"]["by_kind"]
        deep = report["negatives"]["deep"]["by_kind"]
        lines += ["", "| Kind | n | Hit files, default | Hit files, --deep |", "|------|---|--------------------|-------------------|"]
        for kind, row in kinds.items():
            lines.append(f"| {kind} | {row['n']} | {row['hit_fp']} | {deep.get(kind, {}).get('hit_fp', '-')} |")
        for depth in ("default", "deep"):
            for fp in report["negatives"][depth]["false_positives"]:
                lines.append(f"- {depth}: `{fp['name']}` {fp['status']} {', '.join(fp['hits'])}")
    if "latency" in report:
        lines += ["", "## Latency", "", f"Median of {report['latency']['runs']} fresh processes (12 MP rows: one fewer). Report folder written.", "", "| File | Time s | Peak RSS MiB | Status | Complete |", "|------|--------|--------------|--------|----------|"]
        for name, row in report["latency"]["rows"].items():
            if "error" in row:
                lines.append(f"| {name} | error: {row['error']} | | | |")
                continue
            lines.append(f"| {name} | {row['ms'] / 1000:.2f} | {_fmt(row.get('rss_mib'))} | {row.get('status', 'found' if row.get('found') else 'not found')} | {_fmt(row.get('complete'))} |")
    if "hostile" in report:
        lines += ["", "## Hostile input", "", "| File | Bytes | Time s | Extra RSS MiB | Complete | Pixel flag | Skips named |", "|------|-------|--------|---------------|----------|------------|-------------|"]
        for name, row in report["hostile"]["rows"].items():
            if "error" in row:
                lines.append(f"| {name} | {row.get('bytes', '-')} | error: {row['error']} | | | | |")
                continue
            skips = "; ".join(f"{s['what']}: {s['why']}" for s in row["skipped"][:2]) or "-"
            lines.append(f"| {name} | {row['bytes']} | {row['ms'] / 1000:.2f} | {_fmt(row['rss_extra_mib'])} | {_fmt(row['complete'])} | {_fmt(row.get('pixel_flag_found'))} | {skips} |")
    if "budget" in report:
        lines += ["", "## Wall budget", "", "PNG 1024 x 1024 under a small `--budget-ms`. The hunt stops between passes.", "", "| Budget ms | Elapsed ms | Over ms | Complete |", "|-----------|------------|---------|----------|"]
        for row in report["budget"]["rows"]:
            lines.append(f"| {row['wall_ms']} | {row['elapsed_ms']} | {row['over_ms']} | {_fmt(row['complete'])} |")
    if "carve" in report:
        lines += ["", "## Carve on 32 MiB random bytes", "", "| Seed | Time s | Carve hits | Carve findings, any tier | Hits | Flags |", "|------|--------|------------|--------------------------|------|-------|"]
        for row in report["carve"]["rows"]:
            lines.append(f"| {row['seed']} | {row['ms'] / 1000:.2f} | {row['carve_hits']} | {row['carve_findings']} | {row['hits']} | {row['flags']} |")
    if "decode" in report:
        d = report["decode"]
        lines += ["", "## Keyless decode on clean covers", "", f"{d['false_finds']} false finds in {d['n']} clean 128 x 128 covers (4 in 5 PNG, 1 in 5 JPEG). Median {d['median_ms']} ms, slowest {d['max_ms']} ms, in process."]
    if "mutation" in report:
        u = report["mutation"]
        lines += [
            "",
            "## Mutation run",
            "",
            f"{u['n']} mutated copies of {u['seed_files']} gym files, seed {u['seed']}. Unhandled exceptions {u['unhandled']}, "
            f"passes that failed inside the driver {u['pass_errors']}, runs over budget {u['over_budget']}, "
            f"incomplete {u['incomplete']}. Slowest {u['slowest'].get('ms')} ms. Wall {u['wall_ms'] / 1000:.1f} s.",
        ]
    return "\n".join(lines) + "\n"


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--out", type=Path, default=OUT)
    ap.add_argument("--only", nargs="*", choices=SECTIONS, default=None)
    ap.add_argument("--quick", action="store_true", help="skip the 12 MP rows, small mutation and decode runs")
    ap.add_argument("--runs", type=int, default=3)
    ap.add_argument("--mutations", type=int, default=2400)
    ap.add_argument("--n-per-kind", type=int, default=16)
    ap.add_argument("--no-write", action="store_true")
    args = ap.parse_args()
    want = set(args.only or SECTIONS)

    report: dict = {"machine": _machine(), "quick": bool(args.quick)}
    with tempfile.TemporaryDirectory(prefix="veilscan-bench-") as td:
        tmp = Path(td)
        if "gym" in want:
            report["gym"] = bench_gym(tmp)
        if "negatives" in want:
            report["negatives"] = bench_negatives(tmp, args.n_per_kind)
        if "latency" in want:
            report["latency"] = bench_latency(tmp, args.quick, args.runs)
        if "hostile" in want:
            report["hostile"] = bench_hostile(tmp)
            report["budget"] = bench_budget(tmp)
        if "carve" in want:
            report["carve"] = bench_carve(tmp)
        if "decode" in want:
            report["decode"] = bench_decode(40 if args.quick else 200)
        if "mutation" in want:
            report["mutation"] = bench_mutation(tmp, 200 if args.quick else args.mutations)

    text = render(report)
    print(text)
    misses = [name for s in SECTIONS for name, bar in (report.get(s) or {}).get("bars", {}).items() if not bar["ok"]]
    if not args.no_write and not args.only and not args.quick:
        args.out.mkdir(parents=True, exist_ok=True)
        (args.out / "hunt_latest.md").write_text(text, encoding="utf-8")
        (args.out / "hunt_latest.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    if misses:
        print("MISSED: " + "; ".join(misses))
    return 1 if misses else 0


if __name__ == "__main__":
    raise SystemExit(main())
