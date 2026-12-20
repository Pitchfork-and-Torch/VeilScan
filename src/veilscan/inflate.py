"""Bounded zlib inflate shared by decode and hunt. Leaf module: imports nothing from veilscan."""

from __future__ import annotations

import zlib


def inflate_capped(data: bytes, limit: int, wbits: int = zlib.MAX_WBITS) -> tuple[bytes | None, bool]:
    """(output, hit_cap). Output is None on a bad or truncated stream, like zlib.decompress.

    Memory is bounded by limit. Trailing bytes after the stream end are ignored.
    """
    if limit <= 0:
        return None, True
    unbounded = limit >= (1 << 60)
    try:
        engine = zlib.decompressobj(wbits)
        out = engine.decompress(data) if unbounded else engine.decompress(data, limit + 1)
    except zlib.error:
        return None, False
    if not unbounded and len(out) > limit:
        return None, True
    if not engine.eof:
        return None, False
    return out, False
