"""Container metadata without PREFERRED_KEYS. Hunt dumps CTF keys decode used to drop."""

from __future__ import annotations

import struct
from dataclasses import dataclass
from io import BytesIO

from PIL import Image
from PIL.ExifTags import TAGS

from veilscan.hunt import tiers
from veilscan.hunt.budget import bounded_inflate

PNG_MAGIC = b"\x89PNG\r\n\x1a\n"
JPEG_MAGIC = b"\xff\xd8"


@dataclass
class ChunkHit:
    family: str
    method: str
    key: str
    text: str
    offset: int | None = None
    extra: str = ""
    # A registered part of the format that ordinary encoders write.
    standard: bool = False


def _latin_or_utf8(raw: bytes) -> str:
    if not raw:
        return ""
    try:
        return raw.decode("utf-8").strip()
    except UnicodeDecodeError:
        return raw.decode("latin-1", "replace").strip()


def _printable_payload(raw: bytes) -> str:
    if not raw:
        return ""
    text = _latin_or_utf8(raw)
    if not text:
        return ""
    ok = sum(1 for ch in text if ch.isprintable() or ch in "\t\n\r")
    if ok / max(len(text), 1) < 0.85:
        return ""
    return text


def png_chunks(data: bytes) -> list[ChunkHit]:
    out: list[ChunkHit] = []
    if not data.startswith(PNG_MAGIC):
        return out
    pos = 8
    n = len(data)
    while pos + 8 <= n:
        length = struct.unpack(">I", data[pos : pos + 4])[0]
        ctype = data[pos + 4 : pos + 8]
        start = pos + 8
        end = start + length
        if end + 4 > n or length < 0:
            break
        chunk = data[start:end]
        off = pos
        pos = end + 4
        try:
            label = ctype.decode("latin-1")
        except Exception:
            label = repr(ctype)
        if ctype == b"IEND":
            break
        if ctype == b"tEXt":
            key, _, val = chunk.partition(b"\x00")
            text = _latin_or_utf8(val)
            if text:
                k = _latin_or_utf8(key)
                out.append(ChunkHit("container", f"png-tEXt:{k}", k, text, off, standard=_std_text(k, text)))
        elif ctype == b"zTXt":
            key, _, rest = chunk.partition(b"\x00")
            if rest and rest[0] == 0:
                val = bounded_inflate(rest[1:], what="PNG zTXt chunk") or b""
                text = _latin_or_utf8(val)
                if text:
                    k = _latin_or_utf8(key)
                    out.append(ChunkHit("container", f"png-zTXt:{k}", k, text, off, standard=_std_text(k, text)))
        elif ctype == b"iTXt":
            parsed = _parse_itxt(chunk)
            if parsed:
                k, text = parsed
                out.append(ChunkHit("container", f"png-iTXt:{k}", k, text, off, standard=_std_text(k, text)))
        elif ctype not in {
            b"IHDR",
            b"IDAT",
            b"PLTE",
            b"IEND",
            b"gAMA",
            b"cHRM",
            b"pHYs",
            b"iCCP",
            b"sRGB",
            b"bKGD",
            b"tIME",
            b"sBIT",
            b"tRNS",
        }:
            std = label in tiers.PNG_STANDARD_CHUNKS
            text = _printable_payload(chunk)
            if text:
                out.append(ChunkHit("container", f"png-chunk:{label}", label, text, off, extra="unknown-or-ancillary", standard=std))
            elif chunk:
                preview = chunk[:64].hex()
                out.append(
                    ChunkHit(
                        "container",
                        f"png-chunk:{label}",
                        label,
                        f"binary {len(chunk)} bytes hex={preview}",
                        off,
                        extra="binary",
                        standard=std,
                    )
                )
    return out


def _std_key(key: str) -> bool:
    return key.strip().lower() in tiers.PNG_STANDARD_TEXT_KEYS


def _std_text(key: str, text: str) -> bool:
    """A PNG text chunk an encoder writes on its own: a standard key, an editor's
    stock comment, or an ImageMagick hex dump of an EXIF, IPTC, XMP, or ICC profile."""
    if _std_key(key):
        return True
    low = key.strip().lower()
    if low == "comment" and text.strip().lower() in tiers.PNG_STOCK_COMMENTS:
        return True
    if low.startswith("raw profile type "):
        return tiers.RAW_PROFILE.fullmatch(text) is not None
    return False


def _parse_itxt(chunk: bytes) -> tuple[str, str] | None:
    try:
        key, rest = chunk.split(b"\x00", 1)
        if len(rest) < 2:
            return None
        flag = rest[0]
        method = rest[1]
        rest = rest[2:]
        _lang, rest = rest.split(b"\x00", 1)
        _trans, payload = rest.split(b"\x00", 1)
        if flag == 1:
            if method != 0:
                return None
            payload = bounded_inflate(payload, what="PNG iTXt chunk")
            if payload is None:
                return None
        text = payload.decode("utf-8", "replace").strip()
        label = key.decode("latin-1", "replace")
        if text:
            return label, text
    except (ValueError, UnicodeDecodeError):
        return None
    return None


def jpeg_markers(data: bytes) -> list[ChunkHit]:
    out: list[ChunkHit] = []
    if not data.startswith(JPEG_MAGIC):
        return out
    i = 2
    n = len(data)
    while i + 1 < n:
        if data[i] != 0xFF:
            i += 1
            continue
        while i < n and data[i] == 0xFF:
            i += 1
        if i >= n:
            break
        marker = data[i]
        i += 1
        if marker in (0x00, 0x01, 0xD8, 0xD9) or (0xD0 <= marker <= 0xD7):
            continue
        if i + 2 > n:
            break
        seglen = struct.unpack(">H", data[i : i + 2])[0]
        if seglen < 2 or i + seglen > n:
            break
        payload = data[i + 2 : i + seglen]
        off = i - 2
        i += seglen
        if marker == 0xFE:
            text = _latin_or_utf8(payload).strip("\x00").strip()
            if text:
                out.append(ChunkHit("container", "jpeg-COM", "COM", text, off))
        elif 0xE0 <= marker <= 0xEF:
            name = f"APP{marker - 0xE0}"
            std = _jpeg_standard(marker, payload)
            text = _printable_payload(payload)
            if text:
                out.append(ChunkHit("container", f"jpeg-{name}", name, text, off, standard=std))
            elif payload:
                out.append(
                    ChunkHit(
                        "container",
                        f"jpeg-{name}",
                        name,
                        f"binary {len(payload)} bytes",
                        off,
                        extra=payload[:16].hex(),
                        standard=std,
                    )
                )
        if marker == 0xDA:
            break
    out.extend(_exif_all(data))
    return out


def _jpeg_standard(marker: int, payload: bytes) -> bool:
    """True for an APPn segment that ordinary encoders write, in its usual marker."""
    label = tiers.jpeg_segment_label(payload)
    if label is None:
        return False
    if label == "JFIF":
        # Version, units, density, thumbnail size, then exactly the thumbnail.
        if marker != 0xE0 or len(payload) < 14:
            return False
        return len(payload) == 14 + 3 * payload[12] * payload[13]
    if label == "JFXX":
        return marker == 0xE0
    if label in {"Exif", "XMP", "XMP extension"}:
        return marker == 0xE1
    if label in {"ICC profile", "MPF"}:
        return marker == 0xE2
    if label == "Photoshop IRB":
        return marker == 0xED
    if label == "Adobe":
        return marker == 0xEE and len(payload) == 12
    if label == "Ducky":
        return marker == 0xEC
    return False


def _exif_all(data: bytes) -> list[ChunkHit]:
    out: list[ChunkHit] = []
    import warnings

    try:
        with warnings.catch_warnings():
            # A malformed EXIF block is input, not a defect to print.
            warnings.simplefilter("ignore")
            im = Image.open(BytesIO(data))
            exif = im.getexif()
            try:
                sub = exif.get_ifd(0x8769) if exif else None
            except Exception:
                sub = None
    except Exception:
        return out
    if not exif:
        return out

    def walk(mapping, prefix: str) -> None:
        for tag_id, value in mapping.items():
            name = TAGS.get(tag_id, str(tag_id))
            text = _exif_value_to_text(value)
            if text:
                out.append(ChunkHit("container", f"{prefix}:{name}", name, text, standard=tiers.exif_tag_is_standard(name, text)))

    walk(exif, "exif")
    if sub:
        walk(sub, "exif")
    return out


def _exif_value_to_text(value: object) -> str:
    if value is None:
        return ""
    if isinstance(value, bytes):
        from veilscan.hunt.exif_text import _utf16, decode_user_comment, looks_utf16

        if value[:8] in (b"ASCII\x00\x00\x00", b"UNICODE\x00", b"JIS\x00\x00\x00\x00\x00"):
            return decode_user_comment(value, True)
        if looks_utf16(value):
            # XP* tags and some comment writers store UTF-16 with no prefix.
            return _utf16(value, True)
        return _latin_or_utf8(value).strip("\x00").strip()
    if isinstance(value, str):
        return value.strip()
    if isinstance(value, (int, float)):
        return str(value)
    return ""


def gif_comments(data: bytes) -> list[ChunkHit]:
    out: list[ChunkHit] = []
    if data[:6] not in (b"GIF87a", b"GIF89a"):
        return out
    i = 0
    n = len(data)
    while i + 2 < n:
        idx = data.find(b"\x21\xfe", i)
        if idx < 0:
            break
        i = idx + 2
        parts = bytearray()
        while i < n:
            blen = data[i]
            i += 1
            if blen == 0:
                break
            parts.extend(data[i : i + blen])
            i += blen
        text = _latin_or_utf8(bytes(parts))
        if text:
            out.append(ChunkHit("container", "gif-comment", "comment", text, idx))
    return out


def webp_chunks(data: bytes) -> list[ChunkHit]:
    out: list[ChunkHit] = []
    if not (data.startswith(b"RIFF") and len(data) >= 12 and data[8:12] == b"WEBP"):
        return out
    pos = 12
    n = len(data)
    while pos + 8 <= n:
        ctype = data[pos : pos + 4]
        length = struct.unpack("<I", data[pos + 4 : pos + 8])[0]
        start = pos + 8
        end = start + length
        if end > n:
            break
        payload = data[start:end]
        label = ctype.decode("latin-1", "replace")
        text = _printable_payload(payload)
        if text and ctype not in {b"VP8 ", b"VP8L", b"VP8X"}:
            out.append(ChunkHit("container", f"webp:{label}", label, text, pos, standard=ctype in {b"XMP ", b"EXIF", b"ICCP"}))
        pos = end + (length & 1)
    return out


def extract_chunks(data: bytes) -> list[ChunkHit]:
    out: list[ChunkHit] = []
    out.extend(png_chunks(data))
    out.extend(jpeg_markers(data))
    out.extend(gif_comments(data))
    out.extend(webp_chunks(data))
    return out
