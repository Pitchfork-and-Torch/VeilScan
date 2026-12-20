"""Printable strings from raw bytes (CTF strings -n 8)."""

from __future__ import annotations

import re
from functools import lru_cache

# A run longer than this is cut into pieces of this size.
_PIECE = 4097


@lru_cache(maxsize=8)
def _run_re(min_len: int) -> re.Pattern[bytes]:
    return re.compile(rb"[\x20-\x7e]{%d,}" % max(1, min_len))


def extract_strings(data: bytes, min_len: int = 8, limit: int = 400) -> list[str]:
    """Unique printable ASCII runs of at least min_len bytes, in file order.

    The limit is checked at the end of a run, so a long run that was cut into
    pieces can return a few more than limit entries. Callers rely on order
    and content, not on the exact count.
    """
    out: list[str] = []
    seen: set[str] = set()
    n = len(data)
    for match in _run_re(min_len).finditer(data):
        start, end = match.span()
        for pos in range(start, end, _PIECE):
            piece = data[pos : min(end, pos + _PIECE)]
            if len(piece) < min_len:
                continue
            text = piece.decode("ascii")
            if text in seen:
                continue
            seen.add(text)
            out.append(text)
        if end < n and len(out) >= limit:
            return out
    return out[:limit]
