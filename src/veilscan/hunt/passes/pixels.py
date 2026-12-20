"""Pixel passes: palette index LSB, zsteg-class walks, bit-plane QR, and the bit-plane sheet."""

from __future__ import annotations

from veilscan.decode.container import lsb_safe_kind
from veilscan.hunt.bitplanes import qr_findings, render_bitplane_sheet
from veilscan.hunt.context import IMAGE_KINDS, HuntContext
from veilscan.hunt.palette import iter_palette_findings
from veilscan.hunt.passes import hunt_pass
from veilscan.hunt.zsteg import iter_zsteg_findings

# "unknown" stays in: Pillow reads formats that sniff_kind has no name for.
PIXEL_KINDS = IMAGE_KINDS | {"unknown"}


@hunt_pass("palette", PIXEL_KINDS, 72, pixel=True)
def palette(ctx: HuntContext) -> None:
    index, _rgba = ctx.pixels()
    if index is None:
        return
    for finding in iter_palette_findings(index, ctx.cre, deep=ctx.deep, stop_on_flag=ctx.stop_on_flag):
        ctx.emit(finding)
        if ctx.done():
            return


@hunt_pass("zsteg", PIXEL_KINDS, 74, pixel=True)
def zsteg(ctx: HuntContext) -> None:
    index, rgba = ctx.pixels()
    if rgba is None or index is not None or not (lsb_safe_kind(ctx.kind) and ctx.lossless):
        return
    for finding in iter_zsteg_findings(rgba, ctx.cre, deep=ctx.deep, stop_on_flag=ctx.stop_on_flag):
        ctx.emit(finding)
        if ctx.done():
            return


@hunt_pass("qr", PIXEL_KINDS, 76, pixel=True)
def qr(ctx: HuntContext) -> None:
    index, rgba = ctx.pixels()
    if rgba is None:
        return

    def on_cap() -> None:
        ctx.budget.skip("bit-plane QR sweep", "detector area cap at default depth; --deep runs every plane at full size")

    # A lossy decode keeps no bit-plane payload, and its block patterns make
    # every plane look structured. Default depth reads only the picture.
    lossy = not ctx.lossless or ctx.kind == "jpeg" or (ctx.kind == "webp" and b"VP8L" not in ctx.data[:64])
    planes = ctx.deep or not lossy
    if not planes and not ctx.pixels_only:
        ctx.note("Bit-plane QR is not run on lossy pixels at default depth. --deep runs it.")
    for finding in qr_findings(
        rgba, ctx.cre, deep=ctx.deep, planes=planes, on_cap=on_cap, expired=ctx.budget.expired, index=index
    ):
        ctx.emit(finding)
        if ctx.done():
            return


@hunt_pass("bitplane-sheet", PIXEL_KINDS, 80)
def bitplane_sheet(ctx: HuntContext) -> None:
    if ctx.dest is None:
        return
    index, rgba = ctx.pixels()
    arr = index if index is not None else rgba
    if arr is None:
        return
    render_bitplane_sheet(arr, ctx.dest / "bitplanes.png")
    ctx.artifact("bitplanes.png")
