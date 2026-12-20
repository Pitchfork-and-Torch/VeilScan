"""Per-kind extractors: PDF, audio, and JPEG coefficient payloads."""

from __future__ import annotations

from pathlib import Path

from veilscan.hunt.context import HuntContext
from veilscan.hunt.passes import hunt_pass


def _ingest(ctx: HuntContext, passed) -> bool:
    """Notes, artifacts, and findings of a wrapped pass. False when the hunt should stop."""
    for text in passed.notes:
        ctx.note(text)
    for name in passed.artifacts:
        ctx.artifact(name)
    for finding in passed.findings:
        ctx.emit(finding)
        if ctx.done():
            return False
    return True


@hunt_pass("pdf", {"pdf"}, 50)
def pdf(ctx: HuntContext) -> None:
    from veilscan.hunt.pdf import pdf_pass

    passed = pdf_pass(ctx.data, ctx.cre, dest=ctx.dest, stop_on_flag=ctx.stop_on_flag)
    if not _ingest(ctx, passed):
        return
    for label, blob in passed.recurse:
        ctx.child(blob, label)
        if ctx.done():
            return


@hunt_pass("audio", {"wav", "mp3", "flac"}, 52)
def audio(ctx: HuntContext) -> None:
    if ctx.kind == "wav":
        from veilscan.hunt.audio import audio_pass

        passed = audio_pass(ctx.data, ctx.cre, deep=ctx.deep, stop_on_flag=ctx.stop_on_flag, dest=ctx.dest)
    else:
        from veilscan.hunt.compressed_audio import compressed_pass

        passed = compressed_pass(ctx.data, ctx.kind, ctx.cre, deep=ctx.deep, stop_on_flag=ctx.stop_on_flag, dest=ctx.dest)
    _ingest(ctx, passed)


@hunt_pass("jsteg", {"jpeg"}, 60)
def jsteg(ctx: HuntContext) -> None:
    from veilscan.hunt.image import pixel_gate
    from veilscan.hunt.jpeg import iter_jsteg_findings, jsteg_available

    if not jsteg_available():
        ctx.note("jpeglib missing; JSteg extract skipped")
        return
    # The coefficient read allocates for the declared frame, so it obeys the
    # same gate as the pixel decode.
    if pixel_gate(ctx.data, ctx.budget) is not None:
        return
    source = ctx.source if ctx.depth == 0 else None
    for finding in iter_jsteg_findings(ctx.data, source, ctx.cre, stop_on_flag=ctx.stop_on_flag):
        ctx.emit(finding)
        if ctx.done():
            return


@hunt_pass("adapters", {"jpeg"}, 62)
def adapters(ctx: HuntContext) -> None:
    from veilscan.hunt.adapters import run_adapters

    source = ctx.source
    img_path = Path(source) if source and ctx.depth == 0 and Path(source).is_file() else None
    if img_path is None and ctx.dest is not None:
        img_path = ctx.dest / "input.jpg"
        img_path.write_bytes(ctx.data)
    if img_path is not None:
        findings, notes = run_adapters(img_path, wordlist=ctx.wordlist, dest=ctx.dest, cre=ctx.cre)
        for text in notes:
            ctx.note(text)
        for finding in findings:
            ctx.emit(finding)
            if ctx.done():
                return
    elif ctx.wordlist is not None:
        ctx.note("wordlist unused (need a filesystem JPEG path for adapters)")
