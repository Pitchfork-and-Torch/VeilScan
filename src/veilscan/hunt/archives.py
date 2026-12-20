"""Open zip, gzip, bzip2, xz, and tar in memory under the hunt budget. Stdlib only.

Member names are labels. Nothing here writes a file, so a member called
"../../x" is only ever a string in a report.
"""

from __future__ import annotations

import bz2
import io
import lzma
import struct
import tarfile
import zipfile
import zlib
from dataclasses import dataclass
from pathlib import Path

from veilscan.hunt.budget import HuntBudget, current

ZIP_LOCAL = b"PK\x03\x04"
GZIP_MAGIC = b"\x1f\x8b\x08"
BZIP2_MAGIC = b"BZh"
BZIP2_BLOCK = b"1AY&SY"
XZ_MAGIC = b"\xfd7zXZ\x00"

_MAX_PASSWORDS = 64
_CHUNK = 64 * 1024


@dataclass
class Member:
    name: str
    data: bytes
    note: str | None = None


def _safe_name(name: str) -> str:
    return (name or "unnamed")[:200]


def _read_capped(stream, budget: HuntBudget, what: str) -> bytes | None:
    """Read a decompressing stream to its end under the budget. None at a cap."""
    room = budget.inflate_room()
    if room <= 0:
        budget.skip(what, f"total inflate cap {budget.max_total_inflate} bytes")
        return None
    parts: list[bytes] = []
    total = 0
    while True:
        chunk = stream.read(min(_CHUNK, room + 1 - total))
        if not chunk:
            break
        parts.append(chunk)
        total += len(chunk)
        if total > room:
            if room < budget.max_inflate_bytes:
                budget.skip(what, f"total inflate cap {budget.max_total_inflate} bytes")
            else:
                budget.skip(what, f"inflate cap {budget.max_inflate_bytes} bytes per stream")
            return None
    budget.inflated += total
    return b"".join(parts)


def _passwords(wordlist: Path | None) -> list[bytes]:
    if wordlist is None or not Path(wordlist).is_file():
        return []
    out: list[bytes] = []
    text = Path(wordlist).read_text(encoding="utf-8", errors="replace")
    for line in text.splitlines():
        pw = line.strip()
        if pw and pw.encode("utf-8") not in out:
            out.append(pw.encode("utf-8"))
        if len(out) >= _MAX_PASSWORDS:
            break
    return out


def _zip_members(blob: bytes, budget: HuntBudget, wordlist: Path | None) -> list[Member]:
    out: list[Member] = []
    try:
        zf = zipfile.ZipFile(io.BytesIO(blob))
    except Exception:
        return _zip_local_members(blob, budget)
    passwords: list[bytes] | None = None
    with zf:
        infos = [info for info in zf.infolist() if not info.is_dir()]
        if len(infos) > budget.max_members:
            budget.skip("zip members", f"member cap {budget.max_members} of {len(infos)}")
            infos = infos[: budget.max_members]
        for info in infos:
            name = _safe_name(info.filename)
            what = f"zip member {name}"
            if info.flag_bits & 0x1:
                if passwords is None:
                    passwords = _passwords(wordlist)
                raw = None
                used = None
                for pw in passwords:
                    try:
                        with zf.open(info, pwd=pw) as fh:
                            raw = _read_capped(fh, budget, what)
                        used = pw
                        break
                    except Exception:
                        raw = None
                        continue
                if raw is None:
                    hint = "no wordlist password opened it" if passwords else "pass --wordlist to try passwords"
                    out.append(Member(name, b"", f"encrypted zip member {name}: {hint}"))
                else:
                    out.append(Member(name, raw, f"encrypted zip member {name} opened with wordlist password {used.decode('utf-8', 'replace')!r}"))
                continue
            try:
                with zf.open(info) as fh:
                    raw = _read_capped(fh, budget, what)
            except Exception:
                continue
            if raw is None:
                continue
            out.append(Member(name, raw))
    return out


def _zip_local_members(blob: bytes, budget: HuntBudget) -> list[Member]:
    """Members read from local file headers when the central directory is gone."""
    out: list[Member] = []
    pos = 0
    n = len(blob)
    while pos + 30 <= n and blob[pos : pos + 4] == ZIP_LOCAL and len(out) < budget.max_members:
        _ver, bits, method, _t, _d, _crc, csize, _usize, nlen, xlen = struct.unpack("<HHHHHIIIHH", blob[pos + 4 : pos + 30])
        start = pos + 30 + nlen + xlen
        if nlen == 0 or nlen > 1024 or start > n or bits & 0x1:
            break
        name = _safe_name(blob[pos + 30 : pos + 30 + nlen].decode("utf-8", "replace"))
        if method == 0:
            if csize == 0 or start + csize > n:
                break
            raw: bytes | None = blob[start : start + csize]
            used = csize
        elif method == 8:
            room = budget.inflate_room()
            if room <= 0:
                budget.skip(f"zip member {name}", f"total inflate cap {budget.max_total_inflate} bytes")
                break
            try:
                engine = zlib.decompressobj(-zlib.MAX_WBITS)
                raw = engine.decompress(blob[start:], room + 1)
            except zlib.error:
                break
            if len(raw) > room:
                budget.skip(f"zip member {name}", f"inflate cap {budget.max_inflate_bytes} bytes per stream")
                break
            if not engine.eof:
                break
            budget.inflated += len(raw)
            used = len(blob) - start - len(engine.unused_data)
        else:
            break
        out.append(Member(name, raw, "read from the local header; the zip has no usable central directory"))
        pos = start + used
        if bits & 0x8:
            # Optional data descriptor, with or without its signature.
            if blob[pos : pos + 4] == b"PK\x07\x08":
                pos += 16
            elif blob[pos + 12 : pos + 16] == ZIP_LOCAL:
                pos += 12
    return out


def _gzip_name(blob: bytes) -> str:
    if len(blob) < 10:
        return "stream"
    flags = blob[3]
    pos = 10
    if flags & 0x04:
        if pos + 2 > len(blob):
            return "stream"
        pos += 2 + struct.unpack("<H", blob[pos : pos + 2])[0]
    if flags & 0x08:
        end = blob.find(b"\x00", pos)
        if 0 <= end and end - pos <= 255:
            name = blob[pos:end].decode("latin-1", "replace").strip()
            if name:
                return _safe_name(name)
    return "stream"


def _gzip_members(blob: bytes, budget: HuntBudget) -> list[Member]:
    room = budget.inflate_room()
    if room <= 0:
        budget.skip("gzip stream", f"total inflate cap {budget.max_total_inflate} bytes")
        return []
    try:
        engine = zlib.decompressobj(zlib.MAX_WBITS | 16)
        raw = engine.decompress(blob, room + 1)
    except zlib.error:
        return []
    if len(raw) > room:
        budget.skip("gzip stream", f"inflate cap {budget.max_inflate_bytes} bytes per stream")
        return []
    if not raw:
        return []
    budget.inflated += len(raw)
    note = None if engine.eof else "gzip stream is cut short; the readable part is kept"
    return [Member(_gzip_name(blob), raw, note)]


def _stream_members(blob: bytes, budget: HuntBudget, engine, what: str) -> list[Member]:
    room = budget.inflate_room()
    if room <= 0:
        budget.skip(what, f"total inflate cap {budget.max_total_inflate} bytes")
        return []
    try:
        raw = engine.decompress(blob, room + 1)
    except Exception:
        return []
    if len(raw) > room:
        budget.skip(what, f"inflate cap {budget.max_inflate_bytes} bytes per stream")
        return []
    if not raw:
        return []
    budget.inflated += len(raw)
    note = None if engine.eof else f"{what} is cut short; the readable part is kept"
    return [Member("stream", raw, note)]


def _tar_members(blob: bytes, budget: HuntBudget) -> list[Member]:
    out: list[Member] = []
    try:
        tf = tarfile.open(fileobj=io.BytesIO(blob), mode="r:")
    except Exception:
        return out
    with tf:
        count = 0
        try:
            for info in tf:
                if not info.isfile():
                    continue
                count += 1
                if count > budget.max_members:
                    budget.skip("tar members", f"member cap {budget.max_members}")
                    break
                name = _safe_name(info.name)
                try:
                    fh = tf.extractfile(info)
                except Exception:
                    continue
                if fh is None:
                    continue
                raw = _read_capped(fh, budget, f"tar member {name}")
                if raw is None:
                    continue
                out.append(Member(name, raw))
        except Exception:
            return out
    return out


def expand(
    blob: bytes,
    kind: str,
    budget: HuntBudget | None = None,
    *,
    wordlist: Path | None = None,
) -> list[Member]:
    """Members of an archive, in memory. Empty when the bytes are not that archive."""
    b = budget if budget is not None else current()
    if kind == "zip":
        return _zip_members(blob, b, wordlist)
    if kind == "gzip":
        return _gzip_members(blob, b)
    if kind == "bzip2":
        return _stream_members(blob, b, bz2.BZ2Decompressor(), "bzip2 stream")
    if kind == "xz":
        return _stream_members(blob, b, lzma.LZMADecompressor(), "xz stream")
    if kind == "tar":
        return _tar_members(blob, b)
    return []
