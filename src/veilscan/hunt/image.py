"""Load pixels for hunt without destroying palette indices or alpha.

The declared size is read from the header before any decode, so a file that
declares a huge canvas costs nothing. PNG pixels are decoded from an
in-memory copy that holds only the chunks a decoder needs, with fresh CRCs,
so a large text chunk or a stale CRC cannot switch the pixel passes off.
The input bytes are never modified.
"""

from __future__ import annotations

import struct
import warnings
import zlib
from io import BytesIO

import numpy as np
from PIL import Image, ImageOps

from veilscan.hunt.budget import HuntBudget

PNG_MAGIC = b"\x89PNG\r\n\x1a\n"

# Chunks that decide pixel values in Pillow. eXIf carries the orientation.
_PNG_PIXEL_CHUNKS = frozenset({b"IHDR", b"PLTE", b"tRNS", b"IDAT", b"IEND", b"eXIf"})
_PNG_FRAME_CHUNKS = frozenset({b"acTL", b"fcTL", b"fdAT"})
_MAX_EXIF_CHUNK = 1 << 20


def png_pixel_copy(data: bytes, *, frames: bool = False, ihdr: bytes | None = None) -> bytes:
    """PNG bytes with pixel chunks only and recomputed CRCs. Not a PNG: returned as is.

    frames keeps the APNG control and frame chunks. ihdr replaces the 13-byte
    IHDR body, for a rebuilt copy with a corrected size.

    A tail that does not parse as a chunk is kept unchanged, so a truncated
    file still fails to decode the way it did before.
    """
    if not data.startswith(PNG_MAGIC):
        return data
    out = [PNG_MAGIC]
    pos = 8
    n = len(data)
    while pos + 8 <= n:
        length = struct.unpack(">I", data[pos : pos + 4])[0]
        ctype = data[pos + 4 : pos + 8]
        end = pos + 12 + length
        if end > n:
            break
        keep = ctype in _PNG_PIXEL_CHUNKS or (frames and ctype in _PNG_FRAME_CHUNKS)
        if keep and not (ctype == b"eXIf" and length > _MAX_EXIF_CHUNK):
            body = data[pos + 4 : pos + 8 + length]
            if ctype == b"IHDR" and ihdr is not None and length == 13:
                body = b"IHDR" + ihdr
            out.append(data[pos : pos + 4])
            out.append(body)
            out.append(struct.pack(">I", zlib.crc32(body) & 0xFFFFFFFF))
        pos = end
        if ctype == b"IEND":
            return b"".join(out)
    out.append(data[pos:])
    return b"".join(out)


def jpeg_frame(data: bytes) -> dict | None:
    """Frame header facts of a JPEG: size, coding process, and where scan data starts."""
    if not data.startswith(b"\xff\xd8"):
        return None
    i = 2
    n = len(data)
    frame: dict | None = None
    while i + 4 <= n:
        if data[i] != 0xFF:
            i += 1
            continue
        marker = data[i + 1]
        if marker == 0xFF:
            i += 1
            continue
        if marker in (0x00, 0x01, 0xD8) or 0xD0 <= marker <= 0xD7:
            i += 2
            continue
        if marker == 0xD9:
            break
        seglen = struct.unpack(">H", data[i + 2 : i + 4])[0]
        if seglen < 2:
            break
        if marker in (0xC0, 0xC1, 0xC2) and seglen >= 8 and i + 9 <= n and frame is None:
            height, width = struct.unpack(">HH", data[i + 5 : i + 9])
            frame = {
                "width": width,
                "height": height,
                "progressive": marker == 0xC2,
                "scan_offset": None,
                "sof_offset": i,
            }
        if marker == 0xDA:
            if frame is not None:
                frame["scan_offset"] = min(n, i + 2 + seglen)
            break
        i += 2 + seglen
    return frame


def jpeg_data_short(data: bytes) -> tuple[int, int] | None:
    """(width, height) when the scan data cannot fill the declared frame.

    Huffman coding spends at least two bits on every 8x8 luma block in a
    sequential scan (one DC code, one end-of-block code) and at least one bit
    in a progressive one. A file with fewer scan bytes than that was cut
    short or had its height edited.
    """
    frame = jpeg_frame(data)
    if not frame or frame["scan_offset"] is None:
        return None
    width, height = frame["width"], frame["height"]
    if width <= 0 or height <= 0:
        return None
    blocks = ((width + 7) // 8) * ((height + 7) // 8)
    need_bits = blocks * (1 if frame["progressive"] else 2)
    have_bits = (len(data) - frame["scan_offset"]) * 8
    return (width, height) if have_bits < need_bits else None


def declared_size(data: bytes) -> tuple[int, int] | None:
    """(width, height) from the header. No pixel decode."""
    if data.startswith(PNG_MAGIC) and len(data) >= 24 and data[12:16] == b"IHDR":
        width, height = struct.unpack(">II", data[16:24])
        return int(width), int(height)
    frame = jpeg_frame(data)
    if frame:
        return int(frame["width"]), int(frame["height"])
    try:
        with warnings.catch_warnings():
            # Carved bytes that only look like an image are input, not a defect to print.
            warnings.simplefilter("ignore")
            with Image.open(BytesIO(data)) as im:
                return int(im.size[0]), int(im.size[1])
    except Exception:
        return None


def pixel_gate(data: bytes, budget: HuntBudget | None) -> str | None:
    """Reason the pixel passes must not run, or None. Records the skip on the budget."""
    size = declared_size(data)
    if size is None:
        return None
    width, height = size
    if budget is not None and width * height > budget.max_pixels:
        why = f"declared {width}x{height} is over max_pixels {budget.max_pixels}"
        budget.skip("pixel passes", why)
        return why
    if jpeg_data_short(data) is not None:
        why = f"JPEG scan data is too short for the declared {width}x{height}"
        if budget is not None:
            budget.skip("pixel passes", why)
        return why
    return None


def load_hunt_image(
    data: bytes,
    budget: HuntBudget | None = None,
) -> tuple[np.ndarray | None, np.ndarray | None, list[str]]:
    notes: list[str] = []
    why = pixel_gate(data, budget)
    if why is not None:
        return None, None, [f"pixel passes skipped: {why}"]
    try:
        im = Image.open(BytesIO(png_pixel_copy(data)))
        im = ImageOps.exif_transpose(im) or im
    except Exception as exc:  # noqa: BLE001
        return None, None, [f"pixel load failed: {exc}"]

    try:
        index, rgba, more = image_arrays(im)
    except Exception as exc:  # noqa: BLE001
        return None, None, [f"pixel load failed: {exc}"]
    notes.extend(more)
    return index, rgba, notes


def image_arrays(im: Image.Image) -> tuple[np.ndarray | None, np.ndarray, list[str]]:
    """(palette index or None, RGBA, notes) for one decoded frame."""
    notes: list[str] = []
    index = None
    if im.mode == "P":
        index = np.array(im, dtype=np.uint8)

    if im.mode == "RGBA":
        rgba = np.array(im, dtype=np.uint8)
    elif im.mode == "RGB":
        rgb = np.array(im, dtype=np.uint8)
        ones = np.full(rgb.shape[:2], 255, dtype=np.uint8)
        rgba = np.dstack([rgb, ones])
    elif im.mode == "P":
        rgba = np.array(im.convert("RGBA"), dtype=np.uint8)
        notes.append("Paletted: index LSB is separate from this RGBA expand.")
    elif im.mode == "L":
        g = np.array(im, dtype=np.uint8)
        ones = np.full_like(g, 255)
        rgba = np.stack([g, g, g, ones], axis=-1)
    elif im.mode == "LA":
        la = np.array(im, dtype=np.uint8)
        g, a = la[:, :, 0], la[:, :, 1]
        rgba = np.dstack([g, g, g, a])
    else:
        rgba = np.array(im.convert("RGBA"), dtype=np.uint8)
        notes.append(f"converted {im.mode} to RGBA")

    if rgba.dtype != np.uint8:
        rgba = np.clip(rgba, 0, 255).astype(np.uint8)
    return index, rgba, notes


def png_bytes(arr: np.ndarray) -> bytes:
    """Fast lossless PNG of an HxW, HxWx3, or HxWx4 uint8 array, for a nested hunt."""
    buf = BytesIO()
    Image.fromarray(np.ascontiguousarray(arr)).save(buf, format="PNG", compress_level=1)
    return buf.getvalue()


def bmp_hidden_rows(data: bytes, max_pixels: int):
    """Rows of pixel data a BMP holds past its declared height.

    Returns (width, declared height, extra rows, hidden RGB rows, full RGB image)
    or None. The pixel arrays are None unless the image is uncompressed 24 or
    32 bit. Rows come back top row first. A run of zero bytes is not counted.
    """
    if len(data) < 54 or data[:2] != b"BM":
        return None
    offset = int.from_bytes(data[10:14], "little")
    if int.from_bytes(data[14:18], "little") < 40:
        return None
    width = int.from_bytes(data[18:22], "little", signed=True)
    height = int.from_bytes(data[22:26], "little", signed=True)
    bpp = int.from_bytes(data[28:30], "little")
    compression = int.from_bytes(data[30:34], "little")
    top_down = height < 0
    height = abs(height)
    if width <= 0 or height <= 0 or bpp not in (1, 4, 8, 16, 24, 32) or compression not in (0, 3):
        return None
    if offset < 54 or offset >= len(data):
        return None
    row = ((width * bpp + 31) // 32) * 4
    rows = (len(data) - offset) // row
    extra = rows - height
    if extra < 1 or width * rows > max_pixels:
        return None
    tail = data[offset + height * row : offset + rows * row]
    if not any(tail):
        return None
    if bpp not in (24, 32) or compression != 0:
        return width, height, extra, None, None
    step = bpp // 8
    arr = np.frombuffer(data, dtype=np.uint8, count=rows * row, offset=offset).reshape(rows, row)
    bgr = arr[:, : width * step].reshape(rows, width, step)[:, :, :3]
    rgb = np.ascontiguousarray(bgr[:, :, ::-1])
    # File rows run bottom to top unless the height is negative, so the rows
    # past the declared count sit above the picture.
    if top_down:
        return width, height, extra, rgb[height:], rgb
    full = np.ascontiguousarray(rgb[::-1])
    return width, height, extra, full[:extra], full

