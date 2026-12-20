"""Eval-only plants for the v3.0 gym rows: encodings, archives, structure, frames, EXIF.

Each plant returns file bytes. Except for plain-text controls, the ASCII flag
is not in those bytes. Not a hiding product.
"""

from __future__ import annotations

import base64
import bz2
import gzip
import io
import lzma
import struct
import tarfile
import urllib.parse
import zipfile
import zlib

import numpy as np
from PIL import Image

from veilscan.decode.container import plant_jpeg_com, plant_png_itxt, plant_png_text, plant_png_ztxt


def _png(arr: np.ndarray) -> bytes:
    buf = io.BytesIO()
    Image.fromarray(arr).save(buf, format="PNG")
    return buf.getvalue()


def _jpeg(arr: np.ndarray, quality: int = 90, **kw) -> bytes:
    buf = io.BytesIO()
    Image.fromarray(arr).save(buf, format="JPEG", quality=quality, **kw)
    return buf.getvalue()


def _chunk(ctype: bytes, payload: bytes) -> bytes:
    return struct.pack(">I", len(payload)) + ctype + payload + struct.pack(">I", zlib.crc32(ctype + payload) & 0xFFFFFFFF)


def qr_matrix(text: str, module: int = 4, border: int = 4) -> np.ndarray:
    """A QR code as a uint8 image: 0 for dark, 255 for light."""
    import cv2

    code = (np.asarray(cv2.QRCodeEncoder.create().encode(text)) > 0).astype(np.uint8) * 255
    core = code.shape[0]
    # The encoder output carries its own quiet zone of unknown width. Keep it and add ours.
    big = cv2.resize(code, (core * module, core * module), interpolation=cv2.INTER_NEAREST)
    return np.pad(big, border * module, constant_values=255)


def qr_canvas(text: str, size: int = 0, module: int = 4) -> np.ndarray:
    """An RGB canvas holding a QR code of the text."""
    qr = qr_matrix(text, module)
    side = max(size, qr.shape[0])
    canvas = np.full((side, side), 255, dtype=np.uint8)
    off = (side - qr.shape[0]) // 2
    canvas[off : off + qr.shape[0], off : off + qr.shape[1]] = qr
    return np.dstack([canvas] * 3)


# -- encodings ----------------------------------------------------------------

def rot13(text: str) -> str:
    out = []
    for ch in text:
        if "a" <= ch <= "z":
            out.append(chr((ord(ch) - 97 + 13) % 26 + 97))
        elif "A" <= ch <= "Z":
            out.append(chr((ord(ch) - 65 + 13) % 26 + 65))
        else:
            out.append(ch)
    return "".join(out)


def rot47(text: str) -> str:
    return "".join(chr(33 + (ord(ch) - 33 + 47) % 94) if 33 <= ord(ch) <= 126 else ch for ch in text)


def encode_text(flag: str, how: str) -> str:
    raw = flag.encode("utf-8")
    if how == "base64":
        return base64.b64encode(raw).decode()
    if how == "base64-twice":
        return base64.b64encode(base64.b64encode(raw)).decode()
    if how == "base32":
        return base64.b32encode(raw).decode()
    if how == "base85":
        return base64.b85encode(raw).decode()
    if how == "hex":
        return raw.hex()
    if how == "binary":
        return " ".join(f"{b:08b}" for b in raw)
    if how == "decimal":
        return " ".join(str(b) for b in raw)
    if how == "url":
        return "".join(f"%{b:02X}" for b in raw)
    if how == "rot13":
        return rot13(flag)
    if how == "rot47":
        return rot47(flag)
    if how == "reversed":
        return flag[::-1]
    raise ValueError(how)


def plant_encoded(rgb: np.ndarray, flag: str, how: str, carrier: str) -> bytes:
    """The encoded flag in an ordinary text carrier."""
    text = encode_text(flag, how)
    if carrier == "png-text":
        return plant_png_text(rgb, text, key="Comment")
    if carrier == "png-ztxt":
        return plant_png_ztxt(rgb, text, key="Comment")
    if carrier == "png-itxt":
        return plant_png_itxt(rgb, text, key="Description")
    if carrier == "jpeg-com":
        return plant_jpeg_com(rgb, text)
    if carrier == "png-trailing":
        return _png(rgb) + b"\n" + text.encode("ascii") + b"\n"
    if carrier == "text":
        return ("notes\n" + text + "\n").encode("ascii")
    raise ValueError(carrier)


def plant_xor_trailing(rgb: np.ndarray, flag: str, key: int = 0x5A) -> bytes:
    body = (f"the note you want is {flag} and nothing else").encode("utf-8")
    return _png(rgb) + bytes(b ^ key for b in body)


# -- archives -----------------------------------------------------------------

def _zip(members: dict[str, bytes]) -> bytes:
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        for name, raw in members.items():
            zf.writestr(name, raw)
    return buf.getvalue()


def _gzip(raw: bytes) -> bytes:
    buf = io.BytesIO()
    with gzip.GzipFile(fileobj=buf, mode="wb", mtime=0) as fh:
        fh.write(raw)
    return buf.getvalue()


def _note(flag: str) -> bytes:
    # Padding makes the compressor emit real codes, so the flag is not stored raw.
    return (("lorem ipsum dolor sit amet " * 6) + "\n" + flag + "\n" + ("lorem ipsum dolor sit amet " * 6)).encode()


def plant_zip_in_zip(flag: str) -> bytes:
    inner = _zip({"flag.txt": _note(flag)})
    return _zip({"inner.zip": inner, "readme.txt": b"nothing to see\n"})


def plant_trailing_gzip(rgb: np.ndarray, flag: str) -> bytes:
    return _png(rgb) + _gzip(_note(flag))


def plant_tar_member(rgb: np.ndarray, flag: str) -> bytes:
    member = plant_png_ztxt(rgb, flag, key="Comment")
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w") as tf:
        info = tarfile.TarInfo("photo.png")
        info.size = len(member)
        tf.addfile(info, io.BytesIO(member))
    return buf.getvalue()


def plant_xz(flag: str) -> bytes:
    return lzma.compress(_note(flag), format=lzma.FORMAT_XZ)


def plant_bzip2(flag: str) -> bytes:
    return bz2.compress(_note(flag))


def plant_depth3(rgb: np.ndarray, flag: str) -> bytes:
    """zip member, gzip stream, then a PNG whose zTXt holds the flag."""
    png = plant_png_ztxt(rgb, flag, key="Comment")
    return _zip({"layer.gz": _gzip(png)})


# -- PNG structure ------------------------------------------------------------

def _tall_png(rgb: np.ndarray, flag: str) -> tuple[bytes, int]:
    """A PNG with a QR band under the picture. Returns the bytes and the picture height."""
    qr = qr_canvas(flag, size=rgb.shape[1], module=2)
    if qr.shape[1] != rgb.shape[1]:
        pad = np.full((rgb.shape[0], qr.shape[1], 3), 255, dtype=np.uint8)
        pad[:, : rgb.shape[1]] = rgb
        rgb = pad
    return _png(np.vstack([rgb, qr])), rgb.shape[0]


def _set_ihdr_height(png: bytes, height: int, *, fix_crc: bool) -> bytes:
    body = bytearray(png[12:29])
    body[8:12] = struct.pack(">I", height)
    crc = struct.pack(">I", zlib.crc32(bytes(body)) & 0xFFFFFFFF) if fix_crc else png[29:33]
    return png[:12] + bytes(body) + crc + png[33:]


def plant_png_height(rgb: np.ndarray, flag: str, *, fix_crc: bool = True) -> bytes:
    """A QR band below the picture, hidden by a smaller IHDR height."""
    png, shown = _tall_png(rgb, flag)
    return _set_ihdr_height(png, shown, fix_crc=fix_crc)


def plant_png_after_idat(rgb: np.ndarray, flag: str) -> bytes:
    """A second zlib stream in an extra IDAT chunk after the image stream ends."""
    png = _png(rgb)
    iend = png.rfind(b"IEND") - 4
    return png[:iend] + _chunk(b"IDAT", zlib.compress(_note(flag), 9)) + png[iend:]


# -- frames -------------------------------------------------------------------

def plant_frame2_qr(rgb: np.ndarray, flag: str, fmt: str) -> bytes:
    """The flag as a QR code in the second frame or page."""
    qr = qr_canvas(flag, size=rgb.shape[0])
    side = qr.shape[0]
    first = np.full((side, side, 3), 255, dtype=np.uint8)
    first[: rgb.shape[0], : rgb.shape[1]] = rgb[:side, :side]
    a, b = Image.fromarray(first), Image.fromarray(qr)
    buf = io.BytesIO()
    if fmt == "GIF":
        a.convert("P").save(buf, format="GIF", save_all=True, append_images=[b.convert("P")], duration=200)
    else:
        a.save(buf, format=fmt, save_all=True, append_images=[b])
    return buf.getvalue()


# -- EXIF ---------------------------------------------------------------------

def plant_exif_xpcomment(rgb: np.ndarray, flag: str, fmt: str) -> bytes:
    exif = Image.Exif()
    exif[0x9C9C] = flag.encode("utf-16-le") + b"\x00\x00"
    buf = io.BytesIO()
    kw = {"lossless": True} if fmt == "WEBP" else {}
    Image.fromarray(rgb).save(buf, format=fmt, exif=exif, **kw)
    return buf.getvalue()


def plant_exif_usercomment(rgb: np.ndarray, flag: str) -> bytes:
    exif = Image.Exif()
    exif.get_ifd(0x8769)[0x9286] = b"UNICODE\x00" + flag.encode("utf-16-be")
    return _jpeg(rgb, exif=exif)


def plant_exif_thumbnail(rgb: np.ndarray, flag: str) -> bytes:
    """A JPEG whose EXIF thumbnail is a different picture: a QR code of the flag."""
    thumb = _jpeg(qr_canvas(flag), quality=92)
    # IFD0 (no entries) -> IFD1 with JPEGInterchangeFormat and its length.
    ifd1 = 8 + 2 + 4
    thumb_at = ifd1 + 2 + 2 * 12 + 4
    tiff = b"II*\x00" + struct.pack("<I", 8)
    tiff += struct.pack("<H", 0) + struct.pack("<I", ifd1)
    tiff += struct.pack("<H", 2)
    tiff += struct.pack("<HHII", 0x0201, 4, 1, thumb_at)
    tiff += struct.pack("<HHII", 0x0202, 4, 1, len(thumb))
    tiff += struct.pack("<I", 0)
    tiff += thumb
    payload = b"Exif\x00\x00" + tiff
    seg = b"\xff\xe1" + struct.pack(">H", len(payload) + 2) + payload
    base = _jpeg(rgb)
    return base[:2] + seg + base[2:]
