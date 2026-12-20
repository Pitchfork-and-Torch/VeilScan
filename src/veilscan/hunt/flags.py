"""Flag harvest. Hunt uses this, not decode looks_like_token."""

from __future__ import annotations

import re

DEFAULT_FLAG_RE = (
    r"(?:FLAG|CTF|PICOCTF|HTB|THM|picoCTF|flag|ctf)"
    r"\{[^\r\n]{1,256}?\}"
)

_DEFAULT = re.compile(DEFAULT_FLAG_RE, re.IGNORECASE)

# Every default-pattern match holds one of these once lowercased.
# PICOCTF{ and picoCTF{ end in ctf{.
_DEFAULT_NEEDLES = (b"flag{", b"ctf{", b"htb{", b"thm{")


def may_hold_flag(data: bytes, cre: re.Pattern[str] | None = None) -> bool:
    """False only when the flag pattern cannot match in data.

    Exact for the default pattern. A custom pattern always returns True.
    """
    if cre is not None and cre is not _DEFAULT:
        return True
    if b"{" not in data:
        return False
    low = data.lower()
    return any(needle in low for needle in _DEFAULT_NEEDLES)


def compile_flag_re(pattern: str | None) -> re.Pattern[str]:
    if not pattern:
        return _DEFAULT
    return re.compile(pattern, re.IGNORECASE)


def find_flags(text: str, cre: re.Pattern[str] | None = None) -> list[str]:
    if not text:
        return []
    rx = cre or _DEFAULT
    out: list[str] = []
    seen: set[str] = set()
    for m in rx.finditer(text):
        g = m.group(0)
        if any(ord(ch) < 32 or ord(ch) > 126 for ch in g):
            continue
        if g not in seen:
            seen.add(g)
            out.append(g)
    return out


def find_flags_bytes(data: bytes, cre: re.Pattern[str] | None = None) -> list[str]:
    if not data or not may_hold_flag(data, cre):
        return []
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError:
        text = data.decode("latin-1", "replace")
    return find_flags(text, cre)
