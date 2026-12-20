"""PNG structure read: chunk CRCs, rows the header hides, bytes after the pixel data.

This is extract, not repair. A rebuilt image is a new copy in memory (and
under --out). The input bytes are never changed.
"""

from __future__ import annotations

import struct
import zlib
from dataclasses import dataclass, field

PNG_MAGIC = b"\x89PNG\r\n\x1a\n"
_CHANNELS = {0: 1, 2: 3, 3: 1, 4: 2, 6: 4}
_KEEP_TAIL = 64 * 1024
_STEP = 1 << 20
# Rows past the declared height are counted exactly up to this many raw bytes.
_EXTRA_LIMIT = 64 * 1024 * 1024
_MAX_WIDTH_SEARCH = 32768
_MAX_AFTER = 8 * 1024 * 1024


@dataclass
class PngChunk:
    ctype: bytes
    offset: int
    length: int
    crc_ok: bool


@dataclass
class PngStructure:
    chunks: list[PngChunk] = field(default_factory=list)
    width: int = 0
    height: int = 0
    depth: int = 0
    color: int = 0
    interlace: int = 0
    stride: int = 0              # bytes per row, filter byte included
    raw_bytes: int = 0           # inflated IDAT size, counted up to the limit
    raw_capped: bool = False
    corrupt: bool = False
    stream_ended: bool = False
    tail: bytes = b""            # last inflated bytes, for a short surplus
    after_zlib: bytes = b""      # IDAT bytes after the zlib stream end
    bad_crc: list[PngChunk] = field(default_factory=list)
    recovered: tuple[int, int] | None = None  # (width, height) that matches the stored IHDR CRC

    @property
    def expected(self) -> int:
        return self.height * self.stride

    @property
    def rows_present(self) -> int:
        return self.raw_bytes // self.stride if self.stride else 0

    @property
    def surplus(self) -> bytes:
        """Inflated bytes after the last declared row, when they are few enough to keep."""
        extra = self.raw_bytes - self.expected
        if self.interlace or self.raw_capped or extra <= 0 or extra > len(self.tail):
            return b""
        return self.tail[-extra:]

    @property
    def hidden_rows(self) -> int:
        return max(0, self.rows_present - self.height) if self.stride and not self.interlace else 0


def row_stride(width: int, depth: int, color: int) -> int:
    channels = _CHANNELS.get(color)
    if channels is None or depth not in (1, 2, 4, 8, 16) or width <= 0:
        return 0
    return 1 + (width * channels * depth + 7) // 8


def ihdr_body(width: int, height: int, depth: int, color: int, interlace: int = 0) -> bytes:
    return struct.pack(">IIBBBBB", width, height, depth, color, 0, 0, interlace)


def read_structure(data: bytes, *, count_rows: bool = True) -> PngStructure | None:
    """Chunk list and CRC check. With count_rows, the IDAT stream is also inflated and measured."""
    if not data.startswith(PNG_MAGIC):
        return None
    st = PngStructure()
    pos = 8
    n = len(data)
    engine = zlib.decompressobj()
    tail = b""
    ihdr_crc = None
    while pos + 8 <= n:
        length = struct.unpack(">I", data[pos : pos + 4])[0]
        ctype = data[pos + 4 : pos + 8]
        end = pos + 12 + length
        if end > n:
            break
        body = data[pos + 8 : pos + 8 + length]
        stored = struct.unpack(">I", data[end - 4 : end])[0]
        ok = zlib.crc32(data[pos + 4 : pos + 8 + length]) & 0xFFFFFFFF == stored
        chunk = PngChunk(ctype, pos, length, ok)
        st.chunks.append(chunk)
        if not ok:
            st.bad_crc.append(chunk)
        if ctype == b"IHDR" and length == 13 and not st.width:
            st.width, st.height, st.depth, st.color, _c, _f, st.interlace = struct.unpack(">IIBBBBB", body)
            st.stride = row_stride(st.width, st.depth, st.color)
            ihdr_crc = stored
        elif ctype == b"IDAT" and st.stride and count_rows:
            if st.stream_ended:
                # A whole IDAT chunk after the zlib stream already ended.
                st.after_zlib = (st.after_zlib + body)[:_MAX_AFTER]
            elif not st.raw_capped and not st.corrupt:
                tail = _feed(st, engine, body, tail)
        pos = end
        if ctype == b"IEND":
            break
    if count_rows and st.stride and not st.stream_ended and not st.raw_capped and not st.corrupt and st.raw_bytes:
        tail = _feed(st, engine, b"", tail)
    st.tail = tail
    if st.bad_crc and st.bad_crc[0].ctype == b"IHDR" and ihdr_crc is not None and st.stride:
        st.recovered = _recover_size(st, ihdr_crc)
    return st


def _feed(st: PngStructure, engine, buf: bytes, tail: bytes) -> bytes:
    """Inflate one IDAT body in bounded steps. Counts output and keeps only its tail."""
    limit = st.expected + _EXTRA_LIMIT
    first = True
    while buf or first:
        first = False
        try:
            out = engine.decompress(buf, _STEP)
        except zlib.error:
            st.corrupt = True
            break
        st.raw_bytes += len(out)
        if out:
            tail = out[-_KEEP_TAIL:] if len(out) >= _KEEP_TAIL else (tail + out)[-_KEEP_TAIL:]
        if engine.eof:
            st.stream_ended = True
            st.after_zlib = (st.after_zlib + engine.unused_data)[:_MAX_AFTER]
            break
        if st.raw_bytes > limit:
            st.raw_capped = True
            break
        buf = engine.unconsumed_tail
        if not buf and len(out) == _STEP:
            # Output may still be pending with all input consumed.
            first = True
    return tail


def _recover_size(st: PngStructure, stored_crc: int) -> tuple[int, int] | None:
    """Width and height that reproduce the stored IHDR CRC, from the IDAT row count.

    An edited size with a stale CRC still carries the CRC of the true header.
    The inflated size fixes height for each width, so the search is one CRC
    per candidate width.
    """
    if st.raw_capped or st.corrupt or not st.raw_bytes or st.interlace:
        return None

    def crc(width: int, height: int) -> int:
        return zlib.crc32(b"IHDR" + ihdr_body(width, height, st.depth, st.color, st.interlace)) & 0xFFFFFFFF

    for width in [st.width, *range(1, _MAX_WIDTH_SEARCH + 1)]:
        stride = row_stride(width, st.depth, st.color)
        if not stride or st.raw_bytes % stride:
            continue
        height = st.raw_bytes // stride
        if crc(width, height) == stored_crc:
            return width, height
    return None
