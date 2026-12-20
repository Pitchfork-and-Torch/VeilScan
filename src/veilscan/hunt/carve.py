"""Trailing bytes and embedded-file carve. Native. No binwalk required."""

from __future__ import annotations

import struct
import zlib
from dataclasses import dataclass
from pathlib import Path

from veilscan.hunt import archives
from veilscan.hunt.budget import current

PNG_MAGIC = b"\x89PNG\r\n\x1a\n"
JPEG_MAGIC = b"\xff\xd8"
ZIP_LOCAL = b"PK\x03\x04"
PDF_MAGIC = b"%PDF"
RAR4 = b"Rar!\x1a\x07\x00"
RAR5 = b"Rar!\x1a\x07\x01\x00"
GZIP = b"\x1f\x8b\x08"
SEVENZ = b"7z\xbc\xaf'\x1c"
GIF87 = b"GIF87a"
GIF89 = b"GIF89a"
BMP = b"BM"
WEBP_RIFF = b"RIFF"
BZIP2 = b"BZh"
XZ = b"\xfd7zXZ\x00"

# Compressed streams that carve opens through hunt/archives.py.
STREAM_KINDS = frozenset({"gzip", "bzip2", "xz"})
_MAX_BAD_ZIP_TRIES = 64

MAX_ARTIFACT = 8 * 1024 * 1024


@dataclass
class CarveHit:
    kind: str
    offset: int
    length: int
    payload: bytes
    note: str
    inner_files: list[tuple[str, bytes]]
    # Notes from opening the payload, for example an encrypted member.
    member_notes: list[str] | None = None


def png_iend_end(data: bytes) -> int | None:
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


def jpeg_eoi_end(data: bytes) -> int | None:
    if not data.startswith(JPEG_MAGIC):
        return None
    idx = data.rfind(b"\xff\xd9")
    if idx < 0:
        return None
    return idx + 2


def declared_end(data: bytes) -> tuple[str | None, int | None]:
    end = png_iend_end(data)
    if end is not None:
        return "png", end
    end = jpeg_eoi_end(data)
    if end is not None:
        return "jpeg", end
    if data.startswith(b"RIFF") and len(data) >= 8:
        riff_n = struct.unpack("<I", data[4:8])[0]
        return "riff", min(len(data), 8 + riff_n)
    return None, None


def _unzip(blob: bytes, wordlist: Path | None = None) -> tuple[list[tuple[str, bytes]], list[str]]:
    """(members, notes) of a zip under the active hunt budget."""
    members = archives.expand(blob, "zip", current(), wordlist=wordlist)
    files = [(m.name, m.data) for m in members if m.data or not m.note]
    notes = [m.note for m in members if m.note]
    return files, notes


def _valid_png(data: bytes, idx: int) -> bool:
    head = data[idx + 8 : idx + 33]
    if len(head) < 25 or head[:8] != b"\x00\x00\x00\rIHDR":
        return False
    width, height, depth, color = struct.unpack(">IIBB", head[8:18])
    return 0 < width < (1 << 31) and 0 < height < (1 << 31) and depth in (1, 2, 4, 8, 16) and color in (0, 2, 3, 4, 6)


def _valid_jpeg(data: bytes, idx: int) -> bool:
    """SOI, then well-formed header segments, then a frame header that parses.

    Three magic bytes match by chance about once per 16 MiB, so the frame
    header fields are checked too: precision, size, component count, and the
    segment length those imply.
    """
    i = idx + 2
    n = len(data)
    for _ in range(64):
        if i + 4 > n or data[i] != 0xFF:
            return False
        marker = data[i + 1]
        seglen = struct.unpack(">H", data[i + 2 : i + 4])[0]
        if seglen < 2 or i + 2 + seglen > n:
            return False
        if 0xC0 <= marker <= 0xCF and marker not in (0xC4, 0xC8, 0xCC):
            body = data[i + 4 : i + 2 + seglen]
            if len(body) < 6:
                return False
            precision, height, width, ncomp = struct.unpack(">BHHB", body[:6])
            if precision not in (8, 12, 16) or width == 0 or ncomp not in (1, 2, 3, 4) or seglen != 8 + 3 * ncomp:
                return False
            for c in range(ncomp):
                sampling, table = body[7 + 3 * c], body[8 + 3 * c]
                if not (1 <= sampling >> 4 <= 4 and 1 <= sampling & 0x0F <= 4 and table <= 3):
                    return False
            return True
        # Before the frame header only tables, comments, and APPn may appear.
        if not (0xE0 <= marker <= 0xEF or marker in (0xDB, 0xC4, 0xDD, 0xFE)):
            return False
        i += 2 + seglen
    return False


def _valid_pdf(data: bytes, idx: int) -> bool:
    head = data[idx : idx + 8]
    if len(head) < 8 or head[:5] != b"%PDF-" or not (head[5:6].isdigit() and head[6:7] == b"." and head[7:8].isdigit()):
        return False
    return data.find(b"%%EOF", idx) >= 0


def _valid_gif(data: bytes, idx: int) -> bool:
    desc = data[idx + 6 : idx + 13]
    if len(desc) < 7:
        return False
    width, height = struct.unpack("<HH", desc[:4])
    return width > 0 and height > 0


def _valid_gzip(data: bytes, idx: int) -> bool:
    """Header flags in range, and the deflate stream either ends cleanly or runs long."""
    head = data[idx : idx + 10]
    if len(head) < 10 or head[3] & 0xE0:
        return False
    try:
        engine = zlib.decompressobj(zlib.MAX_WBITS | 16)
        out = engine.decompress(data[idx : idx + (1 << 20)], 65536)
    except zlib.error:
        return False
    return bool(out) and (engine.eof or len(out) >= 4096)


def _valid_bzip2(data: bytes, idx: int) -> bool:
    head = data[idx : idx + 10]
    return len(head) == 10 and head[3:4] in b"123456789" and head[4:10] == archives.BZIP2_BLOCK


def _valid_xz(data: bytes, idx: int) -> bool:
    head = data[idx : idx + 12]
    if len(head) < 12 or head[6] != 0 or head[7] > 0x0F:
        return False
    return zlib.crc32(head[6:8]) & 0xFFFFFFFF == struct.unpack("<I", head[8:12])[0]


def _valid_zip_header(data: bytes, idx: int) -> bool:
    head = data[idx : idx + 30]
    if len(head) < 30:
        return False
    version, _bits, method = struct.unpack("<HHH", head[4:10])
    nlen = struct.unpack("<H", head[26:28])[0]
    return (version & 0xFF) <= 63 and method in (0, 1, 6, 8, 9, 12, 14, 93, 95, 98, 99) and 0 < nlen <= 1024


_MAGICS: list[tuple[bytes, str]] = [
    (PNG_MAGIC, "png"),
    (b"\xff\xd8\xff", "jpeg"),
    (ZIP_LOCAL, "zip"),
    (PDF_MAGIC, "pdf"),
    (RAR5, "rar"),
    (RAR4, "rar"),
    (SEVENZ, "7z"),
    (GZIP, "gzip"),
    (BZIP2, "bzip2"),
    (XZ, "xz"),
    (GIF89, "gif"),
    (GIF87, "gif"),
]

_VALIDATORS = {
    "png": _valid_png,
    "jpeg": _valid_jpeg,
    "zip": _valid_zip_header,
    "pdf": _valid_pdf,
    "gzip": _valid_gzip,
    "bzip2": _valid_bzip2,
    "xz": _valid_xz,
    "gif": _valid_gif,
}


def _skip_own_header(data: bytes, offset: int, kind: str) -> bool:
    if offset != 0:
        return False
    if kind == "png" and data.startswith(PNG_MAGIC):
        return True
    if kind == "jpeg" and data.startswith(JPEG_MAGIC):
        return True
    if kind == "gif" and data[:6] in (GIF87, GIF89):
        return True
    if kind == "pdf" and data.startswith(b"%PDF-"):
        return True
    return False


def _in_spans(offset: int, spans: list[tuple[int, int]] | None) -> bool:
    if not spans:
        return False
    return any(a <= offset < b for a, b in spans)


def carve(
    data: bytes,
    ignore_spans: list[tuple[int, int]] | None = None,
    *,
    wordlist: Path | None = None,
) -> list[CarveHit]:
    """Trailing bytes plus embedded files whose header validates.

    A magic alone is not a hit: three bytes match by chance in any large
    file. What follows the magic has to parse as that format.
    """
    hits: list[CarveHit] = []
    n = len(data)
    kind, end = declared_end(data)
    if end is not None and end < n:
        trail = data[end:]
        inner, notes = _unzip(trail, wordlist) if trail.startswith(ZIP_LOCAL) or ZIP_LOCAL in trail else ([], [])
        hits.append(
            CarveHit(
                kind="trailing",
                offset=end,
                length=n - end,
                payload=trail,
                note=f"{n - end} bytes after {kind or 'declared'} end (file is {n})",
                inner_files=inner,
                member_notes=notes,
            )
        )
        if inner:
            hits[-1].kind = "trailing-zip"

    seen_off: set[tuple[str, int]] = set()
    # A trailing zip that opened already listed its members.
    zip_done = bool(hits and hits[-1].kind == "trailing-zip")
    bad_zip = 0
    for magic, label in _MAGICS:
        start = 0
        while True:
            idx = data.find(magic, start)
            if idx < 0:
                break
            start = idx + 1
            if _skip_own_header(data, idx, label):
                continue
            if _in_spans(idx, ignore_spans):
                continue
            if (label, idx) in seen_off:
                continue
            seen_off.add((label, idx))
            check = _VALIDATORS.get(label)
            if check is not None and not check(data, idx):
                continue
            blob = data[idx : min(n, idx + MAX_ARTIFACT)]
            inner: list[tuple[str, bytes]] = []
            notes: list[str] = []
            if label == "zip":
                # A zip that opened owns every later local header up to the
                # end of the data. They are its members, not new archives.
                if zip_done or bad_zip >= _MAX_BAD_ZIP_TRIES:
                    continue
                inner, notes = _unzip(data[idx:], wordlist)
                if not inner and not notes:
                    bad_zip += 1
                    continue
                zip_done = True
                blob = data[idx:]
            elif label in STREAM_KINDS:
                members = archives.expand(data[idx:], label, current())
                inner = [(m.name, m.data) for m in members]
                notes = [m.note for m in members if m.note]
                if not inner:
                    continue
            hits.append(
                CarveHit(
                    kind=label,
                    offset=idx,
                    length=len(blob),
                    payload=blob[: min(len(blob), MAX_ARTIFACT)],
                    note=f"{label} signature at offset {idx}",
                    inner_files=inner,
                    member_notes=notes,
                )
            )

    # A zip that opened owns the bytes after its first header. A signature in
    # there is one of its members, which is reported as a member, so nothing
    # later is a separate hit. A gzip, bzip2, or xz stream that expanded owns
    # its compressed bytes: a magic in there is a literal run, not a second
    # file. An archive appended after such a stream still counts.
    zips = ("zip", "trailing-zip")
    owners = (*zips, *STREAM_KINDS)
    owned = [h for h in hits if h.kind in owners and h.inner_files]
    if owned:
        first = min(owned, key=lambda h: h.offset)
        keep = zips if first.kind in zips else owners
        hits = [
            h
            for h in hits
            if h.offset <= first.offset or h.kind == "trailing" or (h.kind in keep and h.offset == first.offset) or (first.kind not in zips and h.kind in owners)
        ]

    # Dedup trailing zip vs zip-at-same-offset
    uniq: list[CarveHit] = []
    seen: set[tuple[str, int]] = set()
    for h in hits:
        key = (h.kind, h.offset)
        if key in seen:
            continue
        seen.add(key)
        uniq.append(h)
    return uniq
