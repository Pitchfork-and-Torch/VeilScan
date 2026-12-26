from __future__ import annotations

import struct
import zlib
from io import BytesIO
from pathlib import Path

import numpy as np
from PIL import Image

from veilscan.decode.container import PNG_MAGIC, lsb_safe_kind, load_raw_rgb, sniff_kind
from veilscan.decode.layouts import DEFAULT_LAYOUT_ID, LSB_LAYOUTS, get_layout
from veilscan.decode.lsb import extract_bits, pack_bits, plant_bits
from veilscan.hide.frame import MAGIC, find_frame, frame_size_from_prefix, pack_frame, unpack_frame

PNG_HIDE_CHUNK = b"veHt"
IMAGE_SAVE = {
    "png": "PNG",
    "bmp": "BMP",
    "tiff": "TIFF",
}


def _bits_from_bytes(data: bytes) -> np.ndarray:
    bits = np.unpackbits(np.frombuffer(data, dtype=np.uint8), bitorder="big")
    return bits.astype(np.uint8)


def png_chunk(ctype: bytes, body: bytes) -> bytes:
    crc = zlib.crc32(ctype + body) & 0xFFFFFFFF
    return struct.pack(">I", len(body)) + ctype + body + struct.pack(">I", crc)


def insert_png_chunk(data: bytes, ctype: bytes, body: bytes) -> bytes:
    if not data.startswith(PNG_MAGIC):
        raise ValueError("PNG chunk hide needs a PNG carrier")
    pos = 8
    n = len(data)
    while pos + 8 <= n:
        length = struct.unpack(">I", data[pos : pos + 4])[0]
        chunk_type = data[pos + 4 : pos + 8]
        end = pos + 12 + length
        if end > n:
            break
        if chunk_type == b"IEND":
            return data[:pos] + png_chunk(ctype, body) + data[pos:]
        pos = end
    raise ValueError("PNG carrier has no IEND")


def iter_png_chunks(data: bytes):
    if not data.startswith(PNG_MAGIC):
        return
    pos = 8
    n = len(data)
    while pos + 8 <= n:
        length = struct.unpack(">I", data[pos : pos + 4])[0]
        ctype = data[pos + 4 : pos + 8]
        start = pos + 8
        end = start + length
        if end + 4 > n:
            break
        yield ctype, data[start:end]
        pos = end + 4
        if ctype == b"IEND":
            break


def hide_lsb_bytes(data: bytes, frame: bytes, layout_id: str = DEFAULT_LAYOUT_ID) -> bytes:
    rgb, kind, _notes = load_raw_rgb(data)
    if rgb is None or not lsb_safe_kind(kind):
        raise ValueError("LSB hide needs a lossless PNG, BMP, or TIFF carrier")
    layout = get_layout(layout_id)
    bits = _bits_from_bytes(frame)
    marked = plant_bits(rgb, bits, layout)
    buf = BytesIO()
    fmt = IMAGE_SAVE[kind]
    Image.fromarray(marked, mode="RGB").save(buf, format=fmt)
    return buf.getvalue()


def extract_lsb_frame(data: bytes, passphrase: str | None = None, layout_id: str | None = None):
    rgb, kind, _notes = load_raw_rgb(data)
    if rgb is None or not lsb_safe_kind(kind):
        return None
    layouts = [get_layout(layout_id)] if layout_id else list(LSB_LAYOUTS)
    for layout in layouts:
        raw = pack_bits(extract_bits(rgb, layout), msb_first=bool(layout["msb_first"]))
        size = frame_size_from_prefix(raw)
        hit = unpack_frame(raw[:size], passphrase=passphrase) if size is not None else None
        if hit is None:
            hit = find_frame(raw, passphrase=passphrase)
        if hit is not None:
            return hit
    return None


def hide_png_chunk_bytes(data: bytes, frame: bytes) -> bytes:
    return insert_png_chunk(data, PNG_HIDE_CHUNK, frame)


def extract_png_chunk_frame(data: bytes, passphrase: str | None = None):
    for ctype, body in iter_png_chunks(data) or ():
        if ctype != PNG_HIDE_CHUNK:
            continue
        hit = unpack_frame(body, passphrase=passphrase)
        if hit is not None:
            return hit
    return None


def hide_trailer_bytes(data: bytes, frame: bytes) -> bytes:
    return data + frame


def extract_trailer_frame(data: bytes, passphrase: str | None = None):
    idx = data.rfind(MAGIC)
    if idx < 0:
        return None
    return unpack_frame(data[idx:], passphrase=passphrase)


def choose_method(kind: str, method: str) -> str:
    key = (method or "auto").strip().lower()
    if key not in {"auto", "lsb", "png-chunk", "trailer"}:
        raise ValueError(f"unknown hide method {method}")
    if key != "auto":
        return key
    if kind in {"png", "bmp", "tiff"}:
        return "lsb"
    return "trailer"


def hide_bytes(
    data: bytes,
    message: str,
    *,
    passphrase: str | None = None,
    method: str = "auto",
    layout_id: str = DEFAULT_LAYOUT_ID,
) -> tuple[bytes, str]:
    kind = sniff_kind(data)
    chosen = choose_method(kind, method)
    frame = pack_frame(message, passphrase=passphrase)
    if chosen == "lsb":
        return hide_lsb_bytes(data, frame, layout_id=layout_id), chosen
    if chosen == "png-chunk":
        if kind != "png":
            raise ValueError("png-chunk hide needs a PNG carrier")
        return hide_png_chunk_bytes(data, frame), chosen
    return hide_trailer_bytes(data, frame), chosen


def hide_path(
    inp: str | Path,
    out: str | Path,
    message: str,
    *,
    passphrase: str | None = None,
    method: str = "auto",
    layout_id: str = DEFAULT_LAYOUT_ID,
) -> tuple[Path, str]:
    src = Path(inp)
    dest = Path(out)
    blob, chosen = hide_bytes(
        src.read_bytes(),
        message,
        passphrase=passphrase,
        method=method,
        layout_id=layout_id,
    )
    dest.parent.mkdir(parents=True, exist_ok=True)
    dest.write_bytes(blob)
    return dest, chosen
