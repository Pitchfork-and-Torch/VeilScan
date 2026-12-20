"""Hunt driver: sniff the kind, run the registered passes in order under a budget, write the report.

No Linux binaries required. The passes live in `hunt/passes/`.
"""

from __future__ import annotations

import hashlib
import json
import time
from pathlib import Path
from typing import Optional

from veilscan.decode.container import sniff_kind
from veilscan.hunt import budget as budget_mod
from veilscan.hunt.budget import HuntBudget
from veilscan.hunt.context import ARCHIVE_KINDS, IMAGE_KINDS, HuntContext, _Shared
from veilscan.hunt.flags import compile_flag_re
from veilscan.hunt.passes import passes_for
from veilscan.hunt.types import HuntResult

_AUDIO_KINDS = {"wav", "mp3", "flac"}


def hunt_path(
    path: str | Path,
    *,
    out_dir: Optional[Path] = None,
    flag_re: Optional[str] = None,
    stop_on_flag: bool = False,
    wordlist: Optional[Path] = None,
    deep: bool = False,
    budget: Optional[HuntBudget] = None,
) -> HuntResult:
    p = Path(path)
    b = budget if budget is not None else HuntBudget.load()
    size = p.stat().st_size
    cut = size > b.max_input_bytes
    with p.open("rb") as fh:
        data = fh.read(b.max_input_bytes) if cut else fh.read()
    result = hunt_bytes(
        data,
        source=str(p),
        out_dir=out_dir,
        flag_re=flag_re,
        stop_on_flag=stop_on_flag,
        wordlist=wordlist,
        deep=deep,
        budget=b,
        _input_cut=size if cut else None,
    )
    result.path = str(p)
    return result


def _run_passes(ctx: HuntContext) -> None:
    for hp in passes_for(ctx.kind):
        if ctx.done():
            return
        if ctx.pixels_only and not hp.pixel:
            continue
        try:
            hp.run(ctx)
        except Exception as exc:
            # One pass that trips on a damaged file must not cost the other passes.
            ctx.budget.skip(f"pass {hp.name}", f"error {type(exc).__name__}: {str(exc)[:120]}")


def hunt_bytes(
    data: bytes,
    source: str | None = None,
    *,
    out_dir: Optional[Path] = None,
    flag_re: Optional[str] = None,
    stop_on_flag: bool = False,
    wordlist: Optional[Path] = None,
    deep: bool = False,
    budget: Optional[HuntBudget] = None,
    _input_cut: int | None = None,
) -> HuntResult:
    t0 = time.perf_counter()
    b = (budget if budget is not None else HuntBudget.load()).restart()
    cre = compile_flag_re(flag_re)
    kind = sniff_kind(data)
    result = HuntResult(
        path=source,
        sha256=hashlib.sha256(data).hexdigest(),
        kind=kind,
        size=len(data),
    )
    if _input_cut is not None:
        b.skip("input tail", f"file is {_input_cut} bytes, read cap {b.max_input_bytes}")

    dest = Path(out_dir) if out_dir else None
    if dest:
        dest.mkdir(parents=True, exist_ok=True)

    shared = _Shared(
        result=result,
        budget=b,
        cre=cre,
        flag_re=flag_re,
        stop_on_flag=stop_on_flag,
        deep=deep,
        wordlist=wordlist,
        run_child=_run_passes,
    )
    ctx = HuntContext(data=data, kind=kind, source=source, dest=dest, depth=0, shared=shared)

    with budget_mod.use(b):
        _run_passes(ctx)

    stopped = bool(stop_on_flag and shared.flags)
    if not stopped and not b.expired() and not result.hits() and not shared.flags:
        if kind in _AUDIO_KINDS:
            result.notes.append("No metadata flag, PCM LSB flag, spectrogram tone/QR/OCR, or FLAG{}.")
        elif kind == "pdf":
            pass
        elif kind in ARCHIVE_KINDS:
            result.notes.append("No flag or nested payload in the archive members.")
        else:
            result.notes.append("No container text, trailing payload, LSB bitstream, or FLAG{} found.")
            result.notes.append("Encrypted stego and keyed JPEG tools need a later hunt phase or --wordlist adapter.")

    return _finish(result, ctx, t0)


def _report_lines(result: HuntResult) -> list[str]:
    lines = [
        f"VeilScan hunt  sha256={result.sha256}",
        f"kind={result.kind} size={result.size} elapsed_ms={result.elapsed_ms:.1f}",
        f"flags: {', '.join(result.flags) if result.flags else '(none)'}",
        f"complete: {'yes' if result.complete else 'no (see budget notes)'}",
        "",
    ]
    for f in result.findings:
        bit = "FLAG" if f.flag_hit else ("info" if f.tier == "info" else "hit")
        preview = (f.text or "")[:120].replace("\n", " ")
        lines.append(f"[{bit}] {f.family}/{f.method} {f.evidence} {preview}")
    if result.notes:
        lines.append("")
        lines.extend(f"note: {note}" for note in result.notes)
    return lines


def _finish(result: HuntResult, ctx: HuntContext, t0: float) -> HuntResult:
    b = ctx.budget
    dest = ctx.dest
    result.flags = ctx.shared.flags
    for note in b.notes():
        if note not in result.notes:
            result.notes.append(note)
    result.complete = b.complete
    result.elapsed_ms = (time.perf_counter() - t0) * 1000.0
    result.budget = b.to_json()
    if dest is not None:
        result.artifacts.append("findings.json")
        result.artifacts.append("report.txt")
        rgb = None
        try:
            # An early stop can leave the picture undecoded. The gate still applies.
            _index, rgba = ctx.pixels() if ctx.kind in IMAGE_KINDS else (None, None)
            if rgba is not None:
                rgb = rgba
            else:
                spec = dest / "spectrogram.png"
                if spec.is_file():
                    import numpy as np
                    from PIL import Image

                    rgb = np.asarray(Image.open(spec).convert("RGB"))
        except Exception:
            rgb = None
        from veilscan.hunt.hud import render_hunt_report

        bp = dest / "bitplanes.png"
        render_hunt_report(
            result,
            dest / "report.png",
            rgb=rgb,
            bitplane_path=bp if bp.is_file() else None,
        )
        result.artifacts.append("report.png")
        (dest / "report.txt").write_text("\n".join(_report_lines(result)) + "\n", encoding="utf-8")
        (dest / "findings.json").write_text(json.dumps(result.to_json(), indent=2) + "\n", encoding="utf-8")
    return result
