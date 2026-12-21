"""Payload embedding for authorized files. Detection and extract only; not a stripper."""

from __future__ import annotations

import hashlib
import hmac
import os
import struct
import zlib
from dataclasses import dataclass
from io import BytesIO
from pathlib import Path

import numpy as np
from PIL import Image

from veilscan.decode.container import PNG_MAGIC, lsb_safe_kind, sniff_kind
from veilscan.decode.layouts import DEFAULT_LAYOUT_ID, LsbLayout, get_layout
from veilscan.decode.lsb import plant_bits

MAGIC = b"VS31HIDE"
VERSION = 1
FLAG_ENCRYPTED = 0x01
PNG_CHUNK_TYPE = b"vsHd"
PNG_TEXT_KEY = "Comment"
DEFAULT_ITERATIONS = 100_000
MAX_PAYLOAD = 1 << 20
METHODS = ("auto", "lsb", "png-chunk", "trailer")
LOSSLESS_KINDS = frozenset({"png", "bmp", "tiff"})


class HideError(ValueError):
    pass


@dataclass
class HideHit:
    text: str
    family: str
    layout: str
    encrypted: bool
    method: str
    offset: int | None = None
    n_bytes: int = 0
    bbox: tuple[int, int, int, int] | None = None


def hide_path(
    inp: str | Path,
    out: str | Path,
    message: str,
    *,
    method: str = "auto",
    passphrase: str | None = None,
    layout_id: str = DEFAULT_LAYOUT_ID,
    iterations: int = DEFAULT_ITERATIONS,
) -> Path:
    src = Path(inp)
    dest = Path(out)
    data = hide_bytes(
        src.read_bytes(),
        message,
        method=method,
        passphrase=passphrase,
        layout_id=layout_id,
        iterations=iterations,
        out_suffix=dest.suffix,
        source_name=src.name,
    )
    dest.parent.mkdir(parents=True, exist_ok=True)
    dest.write_bytes(data)
    return dest


def hide_bytes(
    data: bytes,
    message: str,
    *,
    method: str = "auto",
    passphrase: str | None = None,
    layout_id: str = DEFAULT_LAYOUT_ID,
    iterations: int = DEFAULT_ITERATIONS,
    out_suffix: str = "",
    source_name: str = "",
) -> bytes:
    text = message if isinstance(message, str) else str(message)
    if text == "":
        raise HideError("message is empty")
    payload = text.encode("utf-8")
    if len(payload) > MAX_PAYLOAD:
        raise HideError("message is larger than 1 MiB")
    key = (method or "auto").strip().lower()
    if key not in METHODS:
        raise HideError(f"unknown method {method!r}. known: {', '.join(METHODS)}")
    secret = _passphrase(passphrase)
    kind = sniff_kind(data)
    chosen = _choose_method(key, kind)
    if chosen == "lsb":
        return _hide_lsb(data, payload, secret, layout_id, iterations, out_suffix, kind)
    if chosen == "png-chunk":
        return _hide_png_chunk(data, text, payload, secret, iterations, kind)
    return _hide_trailer(data, payload, secret, iterations)


def extract_hidden(
    data: bytes,
    *,
    passphrase: str | None = None,
    rgb: np.ndarray | None = None,
    pixels: bool = True,
) -> HideHit | None:
    secret = _passphrase(passphrase)
    hit = _extract_png_chunk(data, secret)
    if hit:
        return hit
    hit = _extract_magic_bytes(data, secret)
    if hit:
        return hit
    if not pixels:
        return None
    if rgb is None:
        rgb = _try_rgb(data)
    if rgb is not None:
        return _extract_lsb(rgb, secret)
    return None


def _passphrase(value: str | None) -> str | None:
    if value is None:
        return None
    text = str(value)
    if text == "":
        return None
    return text


def _choose_method(method: str, kind: str) -> str:
    if method == "auto":
        if kind in LOSSLESS_KINDS:
            return "lsb"
        return "trailer"
    if method == "lsb" and kind not in LOSSLESS_KINDS:
        raise HideError("LSB embedding requires a lossless PNG, BMP, or TIFF")
    if method == "png-chunk" and kind != "png":
        raise HideError("png-chunk embedding requires a PNG file")
    return method


def _hide_lsb(
    data: bytes,
    payload: bytes,
    secret: str | None,
    layout_id: str,
    iterations: int,
    out_suffix: str,
    kind: str,
) -> bytes:
    layout = get_layout(layout_id)
    rgb = _load_rgb_keep(data)
    envelope = wrap_payload(payload, secret, iterations)
    bits = _bytes_to_bits(envelope, bool(layout["msb_first"]))
    if bits.size > _bit_capacity(rgb, layout):
        raise HideError("message does not fit in this image layout")
    marked = plant_bits(rgb, bits, layout)
    fmt = _lossless_format(out_suffix, kind)
    return _save_lossless(marked, fmt)


def _hide_png_chunk(
    data: bytes,
    text: str,
    payload: bytes,
    secret: str | None,
    iterations: int,
    kind: str,
) -> bytes:
    png = data if kind == "png" else _save_lossless(_load_rgb_keep(data), "png")
    if secret:
        body = wrap_payload(payload, secret, iterations)
        return _insert_png_chunk(png, PNG_CHUNK_TYPE, body)
    body = PNG_TEXT_KEY.encode("latin-1") + b"\x00" + text.encode("utf-8")
    return _insert_png_chunk(png, b"tEXt", body)


def _hide_trailer(data: bytes, payload: bytes, secret: str | None, iterations: int) -> bytes:
    return data + wrap_payload(payload, secret, iterations)


def wrap_payload(payload: bytes, passphrase: str | None, iterations: int = DEFAULT_ITERATIONS) -> bytes:
    if passphrase:
        return _encrypt_envelope(payload, passphrase, iterations)
    crc = zlib.crc32(payload) & 0xFFFFFFFF
    return MAGIC + bytes([VERSION, 0]) + struct.pack(">I", len(payload)) + payload + struct.pack(">I", crc)


def unwrap_payload(buf: bytes, passphrase: str | None) -> str | None:
    parsed = _parse_envelope(buf, passphrase)
    if parsed is None:
        return None
    return parsed.decode("utf-8")


def _encrypt_envelope(payload: bytes, passphrase: str, iterations: int) -> bytes:
    rounds = int(iterations)
    if rounds < 1:
        raise HideError("iterations must be >= 1")
    salt = os.urandom(16)
    nonce = os.urandom(16)
    enc_key, mac_key = _derive(passphrase, salt, rounds)
    ct = _xor(payload, _keystream(enc_key, nonce, len(payload)))
    tag = hmac.new(mac_key, nonce + ct, hashlib.sha256).digest()
    return (
        MAGIC
        + bytes([VERSION, FLAG_ENCRYPTED])
        + struct.pack(">I", len(ct))
        + struct.pack(">I", rounds)
        + salt
        + nonce
        + ct
        + tag
    )


def _parse_envelope(buf: bytes, passphrase: str | None) -> bytes | None:
    if len(buf) < 18 or not buf.startswith(MAGIC):
        return None
    ver = buf[8]
    flags = buf[9]
    if ver != VERSION:
        return None
    length = struct.unpack(">I", buf[10:14])[0]
    if length > MAX_PAYLOAD:
        return None
    encrypted = bool(flags & FLAG_ENCRYPTED)
    if encrypted:
        return _decrypt_body(buf, length, passphrase)
    end = 14 + length
    if end + 4 > len(buf):
        return None
    payload = buf[14:end]
    crc = struct.unpack(">I", buf[end : end + 4])[0]
    if zlib.crc32(payload) & 0xFFFFFFFF != crc:
        return None
    return payload


def _decrypt_body(buf: bytes, length: int, passphrase: str | None) -> bytes | None:
    need = 14 + 4 + 16 + 16 + length + 32
    if len(buf) < need:
        return None
    if passphrase is None:
        return None
    rounds = struct.unpack(">I", buf[14:18])[0]
    if rounds < 1 or rounds > 5_000_000:
        return None
    salt = buf[18:34]
    nonce = buf[34:50]
    ct = buf[50 : 50 + length]
    tag = buf[50 + length : 82 + length]
    enc_key, mac_key = _derive(passphrase, salt, rounds)
    expect = hmac.new(mac_key, nonce + ct, hashlib.sha256).digest()
    if not hmac.compare_digest(tag, expect):
        return None
    return _xor(ct, _keystream(enc_key, nonce, length))


def _derive(passphrase: str, salt: bytes, rounds: int) -> tuple[bytes, bytes]:
    dk = hashlib.pbkdf2_hmac("sha256", passphrase.encode("utf-8"), salt, rounds, dklen=64)
    return dk[:32], dk[32:]


def _keystream(key: bytes, nonce: bytes, n: int) -> bytes:
    out = bytearray()
    counter = 0
    while len(out) < n:
        block = hmac.new(key, nonce + counter.to_bytes(8, "big"), hashlib.sha256).digest()
        out.extend(block)
        counter += 1
    return bytes(out[:n])


def _xor(data: bytes, stream: bytes) -> bytes:
    a = np.frombuffer(data, dtype=np.uint8)
    b = np.frombuffer(stream, dtype=np.uint8)
    return np.bitwise_xor(a, b).tobytes()


def _extract_png_chunk(data: bytes, passphrase: str | None) -> HideHit | None:
    if not data.startswith(PNG_MAGIC):
        return None
    pos = 8
    n = len(data)
    while pos + 8 <= n:
        length = struct.unpack(">I", data[pos : pos + 4])[0]
        ctype = data[pos + 4 : pos + 8]
        start = pos + 8
        end = start + length
        if end + 4 > n or length < 0:
            break
        body = data[start:end]
        if ctype == b"IEND":
            break
        if ctype == PNG_CHUNK_TYPE:
            encrypted = bool(body[9] & FLAG_ENCRYPTED) if len(body) > 9 else False
            payload = _parse_envelope(body, passphrase)
            if payload is not None:
                return HideHit(
                    text=payload.decode("utf-8"),
                    family="container",
                    layout="png-vsHd",
                    encrypted=encrypted,
                    method="png-chunk",
                    offset=pos,
                    n_bytes=len(payload),
                )
            if encrypted and passphrase is None:
                return HideHit(
                    text="",
                    family="container",
                    layout="png-vsHd",
                    encrypted=True,
                    method="png-chunk",
                    offset=pos,
                )
        pos = end + 4
    return None


def _extract_magic_bytes(data: bytes, passphrase: str | None) -> HideHit | None:
    start = 0
    while True:
        idx = data.find(MAGIC, start)
        if idx < 0:
            return None
        flags = data[idx + 9] if idx + 9 < len(data) else 0
        encrypted = bool(flags & FLAG_ENCRYPTED)
        payload = _parse_envelope(data[idx:], passphrase)
        if payload is not None:
            return HideHit(
                text=payload.decode("utf-8"),
                family="hide",
                layout="trailer",
                encrypted=encrypted,
                method="trailer",
                offset=idx,
                n_bytes=len(payload),
            )
        if encrypted and passphrase is None:
            return HideHit(
                text="",
                family="hide",
                layout="trailer",
                encrypted=True,
                method="trailer",
                offset=idx,
            )
        start = idx + 1


def _extract_lsb(rgb: np.ndarray, passphrase: str | None) -> HideHit | None:
    from veilscan.decode.layouts import LSB_LAYOUTS
    from veilscan.decode.lsb import extract_bits, pack_bits

    for layout in LSB_LAYOUTS:
        raw = pack_bits(extract_bits(rgb, layout), msb_first=True)
        if not layout["msb_first"]:
            from veilscan.decode.lsb import BIT_REVERSE

            raw = raw.translate(BIT_REVERSE)
        idx = raw.find(MAGIC)
        if idx < 0:
            continue
        flags = raw[idx + 9] if idx + 9 < len(raw) else 0
        encrypted = bool(flags & FLAG_ENCRYPTED)
        payload = _parse_envelope(raw[idx:], passphrase)
        n_prefix = idx + _envelope_size(raw[idx:])
        bbox = _lsb_bbox(rgb.shape, layout, n_prefix)
        if payload is not None:
            return HideHit(
                text=payload.decode("utf-8"),
                family="lsb",
                layout=str(layout["id"]),
                encrypted=encrypted,
                method="lsb",
                offset=idx,
                n_bytes=len(payload),
                bbox=bbox,
            )
        if encrypted and passphrase is None:
            return HideHit(
                text="",
                family="lsb",
                layout=str(layout["id"]),
                encrypted=True,
                method="lsb",
                offset=idx,
                bbox=bbox,
            )
    return None


def _envelope_size(buf: bytes) -> int:
    if len(buf) < 14:
        return 0
    length = struct.unpack(">I", buf[10:14])[0]
    if buf[9] & FLAG_ENCRYPTED:
        return 14 + 4 + 16 + 16 + length + 32
    return 14 + length + 4


def _lsb_bbox(shape: tuple[int, ...], layout: LsbLayout, n_bytes: int) -> tuple[int, int, int, int]:
    h, w = int(shape[0]), int(shape[1])
    n_bits = max(0, int(n_bytes) * 8)
    walk = layout["walk"]
    if walk in {"r", "g", "b"}:
        pixels = n_bits
    else:
        pixels = (n_bits + 2) // 3
    rows = min(h, max(1, (pixels + w - 1) // w))
    return (0, 0, w, rows)


def _bytes_to_bits(data: bytes, msb_first: bool) -> np.ndarray:
    bits = np.unpackbits(np.frombuffer(data, dtype=np.uint8), bitorder="big")
    if not msb_first:
        bits = np.fliplr(bits.reshape(-1, 8)).ravel()
    return bits.astype(np.uint8)


def _bit_capacity(rgb: np.ndarray, layout: LsbLayout) -> int:
    n_pix = int(rgb.shape[0]) * int(rgb.shape[1])
    if layout["walk"] in {"r", "g", "b"}:
        return n_pix
    return n_pix * 3


def _load_rgb_keep(data: bytes) -> np.ndarray:
    im = Image.open(BytesIO(data))
    if im.mode == "P":
        im = im.convert("RGBA")
    elif im.mode == "LA":
        im = im.convert("RGBA")
    elif im.mode == "L":
        im = im.convert("RGB")
    elif im.mode not in ("RGB", "RGBA"):
        im = im.convert("RGB")
    arr = np.asarray(im, dtype=np.uint8)
    if arr.ndim == 2:
        arr = np.stack([arr, arr, arr], axis=-1)
    if arr.shape[2] < 3:
        raise HideError("LSB needs at least 3 channels")
    return np.ascontiguousarray(arr)


def _try_rgb(data: bytes) -> np.ndarray | None:
    kind = sniff_kind(data)
    if not lsb_safe_kind(kind):
        return None
    try:
        return _load_rgb_keep(data)
    except Exception:
        return None


def _lossless_format(suffix: str, kind: str) -> str:
    ext = (suffix or "").lower()
    if ext in {".bmp"}:
        return "bmp"
    if ext in {".tif", ".tiff"}:
        return "tiff"
    if ext in {".png"}:
        return "png"
    if kind in LOSSLESS_KINDS:
        return kind
    return "png"


def _save_lossless(rgb: np.ndarray, fmt: str) -> bytes:
    arr = np.ascontiguousarray(np.clip(rgb, 0, 255).astype(np.uint8))
    if arr.ndim == 2:
        arr = np.stack([arr, arr, arr], axis=-1)
    if arr.shape[2] >= 4:
        im = Image.fromarray(arr[..., :4], mode="RGBA")
    else:
        im = Image.fromarray(arr[..., :3], mode="RGB")
    buf = BytesIO()
    if fmt == "bmp":
        if im.mode == "RGBA":
            im = im.convert("RGB")
        im.save(buf, format="BMP")
    elif fmt == "tiff":
        im.save(buf, format="TIFF", compression="raw")
    else:
        im.save(buf, format="PNG", optimize=False, compress_level=6)
    return buf.getvalue()


def _png_iend_end(data: bytes) -> int | None:
    if not data.startswith(PNG_MAGIC):
        return None
    pos = 8
    n = len(data)
    while pos + 8 <= n:
        length = struct.unpack(">I", data[pos : pos + 4])[0]
        if length < 0 or pos + 12 + length > n:
            return None
        ctype = data[pos + 4 : pos + 8]
        pos = pos + 12 + length
        if ctype == b"IEND":
            return pos
    return None


def _insert_png_chunk(data: bytes, ctype: bytes, body: bytes) -> bytes:
    end = _png_iend_end(data)
    if end is None:
        raise HideError("PNG is missing IEND")
    crc = zlib.crc32(ctype + body) & 0xFFFFFFFF
    chunk = struct.pack(">I", len(body)) + ctype + body + struct.pack(">I", crc)
    iend_start = end - 12
    return data[:iend_start] + chunk + data[iend_start:]
