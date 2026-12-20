"""EXIF text by a bounded TIFF IFD walk. Shared by JPEG APP1, PNG eXIf, TIFF, and WEBP EXIF.

Reads what a generic tag dump garbles: XP* tags (UTF-16LE) and UserComment
by its character-code prefix. Finds the IFD1 thumbnail. Stdlib only.
"""

from __future__ import annotations

import struct
from dataclasses import dataclass, field

from PIL.ExifTags import GPSTAGS, TAGS

_TYPE_SIZE = {1: 1, 2: 1, 3: 2, 4: 4, 5: 8, 6: 1, 7: 1, 8: 2, 9: 4, 10: 8, 11: 4, 12: 8}
_MAX_ENTRIES = 512
_MAX_IFDS = 16
_MAX_VALUE = 1 << 20

_EXIF_IFD = 0x8769
_GPS_IFD = 0x8825
_INTEROP_IFD = 0xA005
_USER_COMMENT = 0x9286
_XP_TAGS = {0x9C9B: "XPTitle", 0x9C9C: "XPComment", 0x9C9D: "XPAuthor", 0x9C9E: "XPKeywords", 0x9C9F: "XPSubject"}
_THUMB_OFFSET = 0x0201
_THUMB_LENGTH = 0x0202


@dataclass
class ExifText:
    name: str
    text: str
    ifd: str
    offset: int


@dataclass
class ExifRead:
    texts: list[ExifText] = field(default_factory=list)
    thumbnail: tuple[int, int] | None = None   # (offset, length) inside the TIFF block


def _clean(text: str) -> str:
    return text.replace("\x00", " ").strip()


def _utf16(raw: bytes, little: bool | None) -> str:
    """Decode UTF-16. Byte order from a BOM, else from where the zero bytes sit, else `little`."""
    if raw[:2] == b"\xff\xfe":
        return _clean(raw[2:].decode("utf-16-le", "replace"))
    if raw[:2] == b"\xfe\xff":
        return _clean(raw[2:].decode("utf-16-be", "replace"))
    even = raw[0::2].count(0)
    odd = raw[1::2].count(0)
    if even != odd:
        little = odd > even
    elif little is None:
        little = True
    return _clean(raw[: len(raw) // 2 * 2].decode("utf-16-le" if little else "utf-16-be", "replace"))


def looks_utf16(raw: bytes) -> bool:
    """True for ASCII-range text stored as UTF-16: every other byte is zero."""
    if len(raw) < 8 or raw[:2] in (b"\xff\xfe", b"\xfe\xff"):
        return len(raw) >= 8
    pairs = len(raw) // 2
    even = raw[0 : pairs * 2 : 2].count(0)
    odd = raw[1 : pairs * 2 : 2].count(0)
    return max(even, odd) >= pairs * 0.8 and min(even, odd) <= pairs * 0.1


def decode_user_comment(raw: bytes, little: bool) -> str:
    code, body = raw[:8], raw[8:]
    if code == b"UNICODE\x00":
        return _utf16(body, little)
    if code == b"ASCII\x00\x00\x00":
        return _clean(body.decode("latin-1", "replace"))
    if code == b"JIS\x00\x00\x00\x00\x00":
        try:
            return _clean(body.decode("shift_jis"))
        except UnicodeDecodeError:
            return _clean(body.decode("latin-1", "replace"))
    # Undefined code: writers often put text with no prefix at all.
    whole = raw if code.strip(b"\x00") else body
    if looks_utf16(whole):
        return _utf16(whole, little)
    try:
        return _clean(whole.decode("utf-8"))
    except UnicodeDecodeError:
        return _clean(whole.decode("latin-1", "replace"))


def _readable(text: str) -> bool:
    if len(text) < 1:
        return False
    ok = sum(1 for ch in text if ch.isprintable() or ch in "\t\n\r")
    return ok / len(text) >= 0.85


def read_exif(tiff: bytes) -> ExifRead:
    """Text tags and the thumbnail span of one TIFF-structured block."""
    out = ExifRead()
    if len(tiff) < 8:
        return out
    if tiff[:2] == b"II":
        end = "<"
    elif tiff[:2] == b"MM":
        end = ">"
    else:
        return out
    little = end == "<"
    if struct.unpack(end + "H", tiff[2:4])[0] != 42:
        return out
    n = len(tiff)
    seen: set[int] = set()
    todo: list[tuple[int, str]] = [(struct.unpack(end + "I", tiff[4:8])[0], "IFD0")]
    main_ifds = 0
    thumb_off = thumb_len = None
    while todo and len(seen) < _MAX_IFDS:
        offset, label = todo.pop(0)
        if offset in seen or offset < 8 or offset + 2 > n:
            continue
        seen.add(offset)
        count = struct.unpack(end + "H", tiff[offset : offset + 2])[0]
        if count > _MAX_ENTRIES:
            continue
        names = GPSTAGS if label == "GPS" else TAGS
        for i in range(count):
            pos = offset + 2 + 12 * i
            if pos + 12 > n:
                break
            tag, typ, cnt = struct.unpack(end + "HHI", tiff[pos : pos + 8])
            size = _TYPE_SIZE.get(typ, 0) * cnt
            if size == 0 or size > _MAX_VALUE:
                continue
            if size <= 4:
                value_at = pos + 8
            else:
                value_at = struct.unpack(end + "I", tiff[pos + 8 : pos + 12])[0]
            if value_at + size > n:
                continue
            raw = tiff[value_at : value_at + size]
            if tag in (_EXIF_IFD, _GPS_IFD, _INTEROP_IFD) and typ in (4, 13) and cnt == 1:
                sub = struct.unpack(end + "I", raw[:4])[0]
                todo.append((sub, {_EXIF_IFD: "Exif", _GPS_IFD: "GPS", _INTEROP_IFD: "Interop"}[tag]))
                continue
            if label.startswith("IFD") and label != "IFD0" and tag in (_THUMB_OFFSET, _THUMB_LENGTH) and typ in (3, 4) and cnt == 1:
                value = struct.unpack(end + ("H" if typ == 3 else "I"), raw[: 2 if typ == 3 else 4])[0]
                if tag == _THUMB_OFFSET:
                    thumb_off = value
                else:
                    thumb_len = value
                continue
            name = names.get(tag, str(tag))
            text = ""
            if tag in _XP_TAGS and label != "GPS":
                name = _XP_TAGS[tag]
                text = _utf16(raw, True)
            elif tag == _USER_COMMENT and label != "GPS":
                text = decode_user_comment(raw, little)
            elif typ == 2:
                text = _clean(raw.decode("utf-8", "replace") if _valid_utf8(raw) else raw.decode("latin-1", "replace"))
            elif typ in (1, 7) and size >= 8 and looks_utf16(raw):
                text = _utf16(raw, little)
            if text and _readable(text):
                out.texts.append(ExifText(name, text[:4096], label, value_at))
        nxt_at = offset + 2 + 12 * count
        if label.startswith("IFD") and nxt_at + 4 <= n:
            nxt = struct.unpack(end + "I", tiff[nxt_at : nxt_at + 4])[0]
            if nxt:
                main_ifds += 1
                todo.append((nxt, f"IFD{main_ifds}"))
    if thumb_off is not None and thumb_len and 0 < thumb_off and thumb_off + thumb_len <= n:
        out.thumbnail = (thumb_off, thumb_len)
    return out


def _valid_utf8(raw: bytes) -> bool:
    try:
        raw.decode("utf-8")
    except UnicodeDecodeError:
        return False
    return True


def exif_blocks(data: bytes, kind: str) -> list[tuple[int, int, int]]:
    """(tiff_start, tiff_end, span_start) of every EXIF block in a JPEG, PNG, WEBP, or TIFF.

    span_start is where the holding segment or chunk begins, so a caller can
    treat the whole block as metadata.
    """
    out: list[tuple[int, int, int]] = []
    n = len(data)
    if kind == "tiff":
        return [(0, n, 0)]
    if kind == "jpeg" and data[:2] == b"\xff\xd8":
        i = 2
        while i + 4 <= n and data[i] == 0xFF:
            marker = data[i + 1]
            if marker in (0xDA, 0xD9):
                break
            seglen = struct.unpack(">H", data[i + 2 : i + 4])[0]
            if seglen < 2 or i + 2 + seglen > n:
                break
            if marker == 0xE1 and data[i + 4 : i + 10] == b"Exif\x00\x00":
                out.append((i + 10, i + 2 + seglen, i))
            i += 2 + seglen
    elif kind == "png" and data[:8] == b"\x89PNG\r\n\x1a\n":
        pos = 8
        while pos + 8 <= n:
            length = struct.unpack(">I", data[pos : pos + 4])[0]
            ctype = data[pos + 4 : pos + 8]
            if pos + 12 + length > n:
                break
            if ctype == b"eXIf":
                out.append((pos + 8, pos + 8 + length, pos))
            if ctype == b"IEND":
                break
            pos += 12 + length
    elif kind == "webp" and data[:4] == b"RIFF" and data[8:12] == b"WEBP":
        pos = 12
        while pos + 8 <= n:
            ctype = data[pos : pos + 4]
            length = struct.unpack("<I", data[pos + 4 : pos + 8])[0]
            if pos + 8 + length > n:
                break
            if ctype == b"EXIF":
                start = pos + 8
                if data[start : start + 6] == b"Exif\x00\x00":
                    start += 6
                out.append((start, pos + 8 + length, pos))
            pos += 8 + length + (length & 1)
    return out
