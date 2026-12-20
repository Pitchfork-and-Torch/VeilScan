"""Decode ladder: undo common text encodings until a flag shows, or give up.

A ladder result is reported only when the flag pattern matches after at
least one step, or when the decoded bytes are a known file kind that the
caller can hunt. There is no "reads like language" acceptance, so a clean
file cannot produce a finding here.
"""

from __future__ import annotations

import base64
import binascii
import codecs
import re
from dataclasses import dataclass
from urllib.parse import unquote_to_bytes

from veilscan.decode.container import sniff_kind
from veilscan.hunt.flags import find_flags_bytes, may_hold_flag

_B64_RE = re.compile(rb"^[A-Za-z0-9+/]+={0,2}$")
_B64URL_RE = re.compile(rb"^[A-Za-z0-9_-]+={0,2}$")
_B32_RE = re.compile(rb"^[A-Za-z2-7]+={0,6}$")
_HEX_RE = re.compile(rb"^[0-9A-Fa-f]+$")
_BIN_RE = re.compile(rb"^[01]+$")
_DEC_RE = re.compile(rb"^\d{1,3}(?:[ ,;]+\d{1,3}){3,}$")
_PCT_RE = re.compile(rb"%[0-9A-Fa-f]{2}")
_TOKEN_RE = re.compile(rb"[A-Za-z0-9+/_-]{16,}={0,2}")
_HEX_SEP_RE = re.compile(rb"(?:0x|\\x|[\s:,;-])")
_WS_RE = re.compile(rb"\s+")

_ROT47 = bytes.maketrans(
    bytes(range(33, 127)),
    bytes(33 + ((c - 33 + 47) % 94) for c in range(33, 127)),
)

_CIPHERS = ("rot13", "rot47", "reverse")
_MIN_ENCODED = 8
_MAX_TOKENS = 8
_XOR_BYTES = 64 * 1024

# Kinds worth a nested hunt when decoded bytes turn out to be a file.
_FILE_KINDS = frozenset({"png", "jpeg", "gif", "webp", "tiff", "wav", "pdf", "flac", "zip", "gzip", "bzip2", "xz", "tar"})


@dataclass(frozen=True)
class Decoded:
    data: bytes
    chain: tuple[str, ...]
    flags: tuple[str, ...]


_TEXT_BYTES = bytes(range(0x20, 0x7F)) + b"\t\n\r"


def _printable(data: bytes) -> bool:
    if not data:
        return False
    other = len(data.translate(None, _TEXT_BYTES))
    return other / len(data) <= 0.1


def _b64(text: bytes) -> bytes | None:
    body = text.rstrip(b"=")
    if len(body) < _MIN_ENCODED or len(body) % 4 == 1:
        return None
    try:
        return base64.b64decode(body + b"=" * (-len(body) % 4), altchars=b"-_" if (b"-" in body or b"_" in body) else None, validate=True)
    except (binascii.Error, ValueError):
        return None


def _b32(text: bytes) -> bytes | None:
    body = text.rstrip(b"=").upper()
    if len(body) < _MIN_ENCODED or len(body) % 8 in (1, 3, 6):
        return None
    try:
        return base64.b32decode(body + b"=" * (-len(body) % 8))
    except (binascii.Error, ValueError):
        return None


def _b85(text: bytes) -> list[tuple[str, bytes]]:
    out: list[tuple[str, bytes]] = []
    if len(text) < 10 or b" " in text:
        return out
    if text.startswith(b"<~") and text.endswith(b"~>"):
        try:
            out.append(("ascii85", base64.a85decode(text, adobe=True)))
        except (ValueError, binascii.Error):
            pass
        return out
    for name, fn in (("base85", base64.b85decode), ("ascii85", base64.a85decode)):
        try:
            out.append((name, fn(text)))
        except (ValueError, binascii.Error):
            continue
    return out


def _hex(text: bytes) -> bytes | None:
    body = _HEX_SEP_RE.sub(b"", text)
    if len(body) < _MIN_ENCODED or len(body) % 2 or not _HEX_RE.match(body):
        return None
    return bytes.fromhex(body.decode("ascii"))


def _binary(text: bytes) -> bytes | None:
    body = _WS_RE.sub(b"", text)
    if len(body) < 32 or len(body) % 8 or not _BIN_RE.match(body):
        return None
    return int(body, 2).to_bytes(len(body) // 8, "big")


def _decimal(text: bytes) -> bytes | None:
    body = text.strip()
    if not _DEC_RE.match(body):
        return None
    values = [int(v) for v in re.split(rb"[ ,;]+", body)]
    if any(v > 255 for v in values):
        return None
    return bytes(values)


def _url(text: bytes) -> bytes | None:
    if len(_PCT_RE.findall(text)) < 2:
        return None
    out = unquote_to_bytes(text)
    return out if out != text else None


def _structural(raw: bytes) -> list[tuple[str, bytes]]:
    """Every decoder whose alphabet fits the whole buffer."""
    out: list[tuple[str, bytes]] = []
    text = _WS_RE.sub(b"", raw)
    if not text:
        return out
    dec = _hex(raw)
    if dec:
        out.append(("hex", dec))
    dec = _binary(raw)
    if dec:
        out.append(("binary", dec))
    dec = _decimal(raw)
    if dec:
        out.append(("decimal", dec))
    if _B32_RE.match(text) and (text.isupper() or text.rstrip(b"=").isupper() or text.endswith(b"=")):
        dec = _b32(text)
        if dec:
            out.append(("base32", dec))
    if _B64_RE.match(text) or _B64URL_RE.match(text):
        dec = _b64(text)
        if dec:
            out.append(("base64", dec))
    dec = _url(raw.strip())
    if dec:
        out.append(("url", dec))
    out.extend(_b85(text))
    return out


def _tokens(raw: bytes) -> list[tuple[str, bytes]]:
    """Encoded runs inside a longer text, for example `note: RkxBR3s...`."""
    out: list[tuple[str, bytes]] = []
    for match in _TOKEN_RE.finditer(raw):
        token = match.group(0)
        if token == raw.strip():
            continue
        for name, dec in _structural(token):
            if name in {"base64", "base32", "hex"}:
                out.append((name, dec))
        if len(out) >= _MAX_TOKENS:
            break
    return out


def _cipher(name: str, raw: bytes) -> bytes:
    if name == "rot13":
        return codecs.encode(raw.decode("latin-1"), "rot_13").encode("latin-1")
    if name == "rot47":
        return raw.translate(_ROT47)
    return raw[::-1]


def encoded_shape(text: str) -> bool:
    """True when a whole printable run is base64, base32, or hex shaped and long enough to matter."""
    if len(text) < 16:
        return False
    raw = text.encode("ascii", "ignore")
    if _HEX_RE.match(raw) and len(raw) % 2 == 0:
        return True
    if _B32_RE.match(raw) and raw.rstrip(b"=").isupper() and len(raw) % 8 == 0:
        return True
    # Base64 of text always mixes case or digits. A plain word does not.
    if (_B64_RE.match(raw) or _B64URL_RE.match(raw)) and len(raw) % 4 == 0:
        classes = sum((any(c.islower() for c in text), any(c.isupper() for c in text), any(c.isdigit() for c in text)))
        return classes >= 2
    return False


def ladder(raw: bytes, cre, *, max_depth: int = 3, max_nodes: int = 64) -> list[Decoded]:
    """Breadth-first decode of raw. Returns flag-bearing results and decoded files.

    Structural decoders (base64, base32, base85, hex, binary, decimal, URL)
    go first at each level. The ciphers (ROT13, ROT47, reverse) never repeat
    in a chain and are tried at most twice per chain.
    """
    out: list[Decoded] = []
    if not raw or len(raw) < 4:
        return out
    seen: set[bytes] = {raw}
    seen_flags: set[str] = set()
    queue: list[tuple[bytes, tuple[str, ...]]] = [(raw, ())]
    nodes = 0
    head = 0
    while head < len(queue) and nodes < max_nodes:
        data, chain = queue[head]
        head += 1
        steps: list[tuple[str, bytes]] = list(_structural(data))
        if _printable(data):
            steps.extend(_tokens(data))
            used = [c for c in chain if c in _CIPHERS]
            if len(used) < 2:
                for name in _CIPHERS:
                    if name not in used and (not chain or chain[-1] != name):
                        steps.append((name, _cipher(name, data)))
        for name, dec in steps:
            if nodes >= max_nodes:
                break
            if not dec or len(dec) < 4 or dec in seen:
                continue
            seen.add(dec)
            nodes += 1
            new_chain = (*chain, name)
            flags = tuple(find_flags_bytes(dec, cre)) if may_hold_flag(dec, cre) else ()
            if flags:
                fresh = tuple(f for f in flags if f not in seen_flags)
                if fresh:
                    seen_flags.update(fresh)
                    out.append(Decoded(dec, new_chain, fresh))
                continue
            if name not in _CIPHERS and not _printable(dec):
                if sniff_kind(dec) in _FILE_KINDS:
                    out.append(Decoded(dec, new_chain, ()))
                continue
            if len(new_chain) < max_depth:
                queue.append((dec, new_chain))
    return out


def xor_scan(raw: bytes, cre, *, limit: int = _XOR_BYTES) -> list[Decoded]:
    """Single-byte XOR over the start of a raw buffer. One result per key that shows a flag."""
    out: list[Decoded] = []
    sample = raw[:limit]
    if len(sample) < 6:
        return out
    seen: set[str] = set()
    for key in range(1, 256):
        dec = sample.translate(bytes(b ^ key for b in range(256)))
        if not may_hold_flag(dec, cre):
            continue
        flags = tuple(f for f in find_flags_bytes(dec, cre) if f not in seen)
        if flags:
            seen.update(flags)
            out.append(Decoded(dec, (f"xor:0x{key:02x}",), flags))
    return out
