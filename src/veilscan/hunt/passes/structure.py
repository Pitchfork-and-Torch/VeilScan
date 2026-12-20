"""Structure passes: EXIF text, PNG structure, JPEG frame height, and later frames."""

from __future__ import annotations

from io import BytesIO

import numpy as np

from veilscan.hunt import tiers
from veilscan.hunt.budget import bounded_inflate
from veilscan.hunt.context import HuntContext
from veilscan.hunt.flags import find_flags, find_flags_bytes
from veilscan.hunt.passes import hunt_pass
from veilscan.hunt.types import HuntFinding

_MAX_ARTIFACT_PIXELS = 64_000_000


def _text_of(raw: bytes) -> str | None:
    if not raw:
        return None
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError:
        text = raw.decode("latin-1")
    printable = sum(1 for ch in text if ch.isprintable() or ch in "\t\n\r")
    if printable < len(text) * 0.9:
        return None
    return text[:4096]


# -- EXIF ---------------------------------------------------------------------

@hunt_pass("exif-text", {"jpeg", "png", "webp", "tiff"}, 12)
def exif_text(ctx: HuntContext) -> None:
    from veilscan.hunt.exif_text import exif_blocks, read_exif

    data = ctx.data
    have = {(f.text or "").strip() for f in ctx.result.findings if f.depth == ctx.depth and f.method.startswith("exif:")}
    for start, end, span_start in exif_blocks(data, ctx.kind):
        block = data[start:end]
        read = read_exif(block)
        for item in read.texts:
            if item.text in have:
                continue
            have.add(item.text)
            hits = find_flags(item.text, ctx.cre)
            extra: dict = {"key": item.name, "ifd": item.ifd}
            if tiers.exif_tag_is_standard(item.name, item.text):
                extra["standard"] = True
            ctx.emit(
                HuntFinding(
                    family="container",
                    method=f"exif:{item.name}",
                    confidence=0.95 if hits else 0.80,
                    evidence=f"EXIF {item.ifd} {item.name}",
                    text=item.text,
                    offset=start + item.offset,
                    length=len(item.text),
                    flag_hit=bool(hits),
                    extra=extra,
                ),
                flags=hits,
            )
            if ctx.done():
                return
        if read.thumbnail is not None and ctx.kind != "tiff":
            off, length = read.thumbnail
            thumb = block[off : off + length]
            # The thumbnail is part of the metadata block, not a carved file.
            ctx.state.setdefault("ignore_spans", []).append((span_start, end))
            artifact = None
            if ctx.dest is not None:
                artifact = "exif_thumbnail.bin"
                (ctx.dest / artifact).write_bytes(thumb)
                ctx.artifact(artifact)
            hits = find_flags_bytes(thumb, ctx.cre)
            fid = ctx.emit(
                HuntFinding(
                    family="container",
                    method="exif-thumbnail",
                    confidence=0.80,
                    evidence=f"EXIF thumbnail, {length} bytes",
                    offset=start + off,
                    length=length,
                    artifact_name=artifact,
                    flag_hit=bool(hits),
                    extra={"standard": True},
                ),
                flags=hits,
            )
            if not hits:
                ctx.child(thumb, "exif-thumbnail", parent=fid, lossless=False)
            if ctx.done():
                return


# -- PNG ----------------------------------------------------------------------

def _save_png(ctx: HuntContext, blob: bytes, name: str) -> str | None:
    if ctx.dest is None:
        return None
    (ctx.dest / name).write_bytes(blob)
    ctx.artifact(name)
    return name


def _decode_png(blob: bytes):
    from PIL import Image

    from veilscan.hunt.image import image_arrays

    try:
        return image_arrays(Image.open(BytesIO(blob)))[:2]
    except Exception:
        return None


@hunt_pass("png-structure", {"png"}, 14)
def png_structure(ctx: HuntContext) -> None:
    from veilscan.hunt.image import declared_size, png_pixel_copy
    from veilscan.hunt.png_structure import ihdr_body, read_structure

    size = declared_size(ctx.data)
    count_rows = size is not None and 0 < size[0] * size[1] <= ctx.budget.max_pixels
    st = read_structure(ctx.data, count_rows=count_rows)
    if st is None:
        return

    for chunk in st.bad_crc[:8]:
        name = chunk.ctype.decode("latin-1")
        evidence = f"{name} chunk at offset {chunk.offset}: stored CRC does not match the chunk bytes"
        if chunk.ctype == b"IHDR" and st.recovered:
            evidence += f"; size {st.recovered[0]}x{st.recovered[1]} reproduces the stored CRC"
        ctx.emit(
            HuntFinding(
                family="structure",
                method="png-crc",
                confidence=0.90,
                evidence=evidence,
                offset=chunk.offset,
                length=chunk.length + 12,
                extra={"chunk": name},
            )
        )
    if len(st.bad_crc) > 8:
        ctx.note(f"{len(st.bad_crc)} PNG chunks have a CRC mismatch; the first 8 are listed.")

    if st.raw_capped:
        ctx.budget.skip(
            "PNG image data past the declared rows",
            f"counted {st.raw_bytes} bytes, the stream holds more",
        )

    true_size = None
    if st.recovered and st.recovered != (st.width, st.height):
        true_size = st.recovered
        method = "png-size-recovered"
        evidence = (
            f"header declares {st.width}x{st.height}; the pixel data and the stored IHDR CRC "
            f"fit {true_size[0]}x{true_size[1]}"
        )
    elif st.hidden_rows:
        # A small file must not buy a large hunt. Hidden rows are rebuilt up to the
        # largest of one stream's inflate cap, four declared pictures, and 32 times
        # the file, which a cut photo or screenshot never reaches.
        room_bytes = max(ctx.budget.max_inflate_bytes, 4 * st.expected, 32 * len(ctx.data))
        room = max(1, room_bytes // st.stride)
        if st.hidden_rows > room:
            ctx.budget.skip(
                "PNG rows past the declared height",
                f"{st.hidden_rows - room} of {st.hidden_rows} hidden rows not hunted, "
                f"rebuild limit {room_bytes} bytes (max_inflate_bytes, the declared size, or the file size)",
            )
        true_size = (st.width, st.height + min(st.hidden_rows, room))
        method = "png-hidden-rows"
        evidence = (
            f"pixel data holds {st.rows_present} rows, header declares {st.height}: "
            f"{st.hidden_rows} rows are not shown"
        )
    if true_size is not None and true_size[0] * true_size[1] <= min(ctx.budget.max_pixels, _MAX_ARTIFACT_PIXELS):
        rebuilt = png_pixel_copy(ctx.data, ihdr=ihdr_body(true_size[0], true_size[1], st.depth, st.color, st.interlace))
        arrays = _decode_png(rebuilt)
        if arrays is not None:
            artifact = _save_png(ctx, rebuilt, "png_full_size.png")
            extra = {"declared": [st.width, st.height], "recovered": list(true_size)}
            if method == "png-hidden-rows" and true_size[1] < st.rows_present:
                extra = {"declared": [st.width, st.height], "recovered": [st.width, st.rows_present], "rebuilt": list(true_size)}
            fid = ctx.emit(
                HuntFinding(
                    family="structure",
                    method=method,
                    confidence=0.92,
                    evidence=evidence,
                    artifact_name=artifact,
                    extra=extra,
                )
            )
            index, rgba = arrays
            if true_size[0] == st.width and true_size[1] > st.height:
                # Only the rows the header hides. The shown rows are hunted as the file.
                index = index[st.height :] if index is not None else None
                rgba = rgba[st.height :]
                label = "png-hidden-rows"
            else:
                label = "png-full-size"
            ctx.child_pixels(index, rgba, label, parent=fid)
            if ctx.done():
                return
    elif true_size is not None:
        ctx.budget.skip("PNG full-size rebuild", f"{true_size[0]}x{true_size[1]} is over max_pixels")

    surplus = st.surplus
    if surplus and not st.hidden_rows and st.recovered is None:
        hits = find_flags_bytes(surplus, ctx.cre)
        fid = ctx.emit(
            HuntFinding(
                family="structure",
                method="png-idat-surplus",
                confidence=0.95 if hits else 0.85,
                evidence=f"{len(surplus)} bytes in the image stream after the last declared row",
                text=_text_of(surplus),
                length=len(surplus),
                flag_hit=bool(hits),
            ),
            flags=hits,
            ladder=False,
        )
        if not hits and not ctx.child(surplus, "png-idat-surplus", parent=fid):
            ctx.ladder_blob(surplus, fid, "structure/png-idat-surplus")
        if ctx.done():
            return

    if st.after_zlib:
        raw = st.after_zlib
        inner = bounded_inflate(raw, ctx.budget, what="PNG second zlib stream")
        evidence = f"{len(raw)} bytes in IDAT after the end of the image zlib stream"
        if inner:
            evidence += f"; a second zlib stream of {len(inner)} bytes"
        payload = inner or raw
        hits = find_flags_bytes(payload, ctx.cre)
        artifact = None
        if ctx.dest is not None:
            artifact = "png_after_zlib.bin"
            (ctx.dest / artifact).write_bytes(payload)
            ctx.artifact(artifact)
        fid = ctx.emit(
            HuntFinding(
                family="structure",
                method="png-after-zlib",
                confidence=0.97 if hits else 0.88,
                evidence=evidence,
                text=_text_of(payload),
                length=len(raw),
                artifact_name=artifact,
                flag_hit=bool(hits),
            ),
            flags=hits,
            ladder=False,
        )
        if not hits and not ctx.child(payload, "png-after-zlib", parent=fid):
            ctx.ladder_blob(payload, fid, "structure/png-after-zlib")


# -- JPEG ---------------------------------------------------------------------

@hunt_pass("jpeg-height", {"jpeg"}, 16)
def jpeg_height(ctx: HuntContext) -> None:
    from veilscan.hunt.image import jpeg_frame, pixel_gate, png_bytes
    from veilscan.hunt.jpeg import hidden_rows

    if pixel_gate(ctx.data, ctx.budget) is not None:
        return
    frame = jpeg_frame(ctx.data)
    found = hidden_rows(ctx.data, ctx.budget.max_pixels)
    if not frame or found is None:
        return
    full, rgb = found
    height = frame["height"]
    artifact = None
    if ctx.dest is not None:
        artifact = "jpeg_full_height.png"
        (ctx.dest / artifact).write_bytes(png_bytes(rgb))
        ctx.artifact(artifact)
    ctx.note(
        f"JPEG scan data continues past the declared height {height} "
        f"(about {full} rows decode). This is a structural note, not a payload claim."
    )
    fid = ctx.emit(
        HuntFinding(
            family="structure",
            method="jpeg-hidden-rows",
            confidence=0.80,
            evidence=f"scan data decodes to about {full} rows, frame header declares {height}",
            artifact_name=artifact,
            extra={"declared": [frame["width"], height], "recovered": [frame["width"], full]},
        )
    )
    below = rgb[height:]
    ones = np.full(below.shape[:2], 255, dtype=np.uint8)
    ctx.child_pixels(None, np.dstack([below, ones]), "jpeg-hidden-rows", parent=fid, lossless=False)


# -- BMP ----------------------------------------------------------------------

@hunt_pass("bmp-height", {"bmp"}, 16)
def bmp_height(ctx: HuntContext) -> None:
    from veilscan.hunt.image import bmp_hidden_rows, png_bytes

    found = bmp_hidden_rows(ctx.data, ctx.budget.max_pixels)
    if found is None:
        return
    width, height, extra, hidden, full = found
    artifact = None
    if ctx.dest is not None and full is not None:
        artifact = "bmp_full_height.png"
        (ctx.dest / artifact).write_bytes(png_bytes(full))
        ctx.artifact(artifact)
    ctx.note(
        f"BMP pixel data continues for {extra} rows past the declared height {height}. "
        "This is a structural note, not a payload claim."
    )
    fid = ctx.emit(
        HuntFinding(
            family="structure",
            method="bmp-hidden-rows",
            confidence=0.80,
            evidence=f"pixel data holds {height + extra} rows of {width} pixels, header declares {height}",
            artifact_name=artifact,
            extra={"declared": [width, height], "recovered": [width, height + extra]},
        )
    )
    if hidden is not None:
        ones = np.full(hidden.shape[:2], 255, dtype=np.uint8)
        ctx.child_pixels(None, np.dstack([hidden, ones]), "bmp-hidden-rows", parent=fid)


# -- frames -------------------------------------------------------------------

@hunt_pass("frames", {"gif", "png", "webp", "tiff"}, 78)
def frames(ctx: HuntContext) -> None:
    from veilscan.hunt.frames import FrameRead, frame_count, iter_frames, lossless_frames
    from veilscan.hunt.image import pixel_gate

    if ctx.pixels_only or frame_count(ctx.data, ctx.kind) < 2:
        return
    if pixel_gate(ctx.data, ctx.budget) is not None:
        return
    state = FrameRead()
    lossless = lossless_frames(ctx.data, ctx.kind)
    fid = None
    for frame in iter_frames(
        ctx.data,
        ctx.kind,
        max_frames=ctx.budget.max_frames,
        max_pixels=ctx.budget.max_pixels,
        state=state,
    ):
        if fid is None:
            fid = ctx.emit(
                HuntFinding(
                    family="structure",
                    method="frames",
                    confidence=0.80,
                    evidence=f"{ctx.kind} with {state.count} frames or pages; each distinct one gets the pixel passes",
                    extra={"standard": True, "frames": state.count},
                )
            )
        ctx.child_pixels(frame.index, frame.rgba, f"frame:{frame.number}", parent=fid, lossless=lossless)
        if ctx.done():
            break
    if state.skipped:
        ctx.budget.skip("later frames", state.skipped)
