"""The v3 fast paths return what the v2 loops returned.

The v2 implementations are kept here as the reference. Inputs are seeded:
random bytes, text-heavy bytes, and buffers built to sit on the edges (run
length 7 and 8, tab and newline inside a run, tokens next to binary).
"""

from __future__ import annotations

import re

import numpy as np
import pytest

from veilscan.decode import lsb, score
from veilscan.decode.layouts import LSB_LAYOUTS, MAX_MESSAGE_BYTES, MIN_UNFRAMED_CHARS
from veilscan.hunt.strings import extract_strings

_TOKEN_FIND_V2 = re.compile(
    r"[A-Z]{3,}[A-Z0-9_]*:"
    r"(?:[A-Z0-9_./=+\-]{6,64}(?::[A-Z0-9_./=+\-]{2,64})*"
    r"|[A-Z0-9_]+(?::[A-Z0-9_./=+\-]{2,64})+)"
)


def strings_v2(data: bytes, min_len: int = 8, limit: int = 400) -> list[str]:
    out: list[str] = []
    buf = bytearray()
    seen: set[str] = set()

    def flush() -> None:
        if len(buf) < min_len:
            buf.clear()
            return
        s = buf.decode("ascii")
        buf.clear()
        if s in seen:
            return
        seen.add(s)
        out.append(s)

    for b in data:
        if 0x20 <= b <= 0x7E:
            buf.append(b)
            if len(buf) > 4096:
                flush()
        else:
            flush()
            if len(out) >= limit:
                return out
    flush()
    return out[:limit]


def printable_prefix_v2(raw: bytes) -> bytes:
    acc = bytearray()
    i = 0
    while i < min(len(raw), MAX_MESSAGE_BYTES):
        b = raw[i]
        if 0x20 <= b <= 0x7E or b in (0x09, 0x0A, 0x0D):
            acc.append(b)
            i += 1
            continue
        break
    return bytes(acc)


def split_frames_v2(raw: bytes) -> list[tuple[bytes, bool]]:
    out: list[tuple[bytes, bool]] = []
    if not raw:
        return out
    if b"\x00" in raw:
        for seg in raw.split(b"\x00")[:-1]:
            if seg:
                out.append((seg, True))
    if len(raw) >= 4:
        n = int.from_bytes(raw[:4], "little", signed=False)
        if 2 <= n <= min(MAX_MESSAGE_BYTES, len(raw) - 4):
            out.append((raw[4 : 4 + n], True))
    prefix = printable_prefix_v2(raw)
    if prefix:
        out.append((prefix, False))
    return out


def run_candidates_v2(raw: bytes) -> list[tuple[bytes, bool]]:
    out = split_frames_v2(raw)
    seen = {payload for payload, _ in out}
    ascii_map = "".join(chr(b) if 32 <= b < 127 else " " for b in raw)
    for tok in _TOKEN_FIND_V2.findall(ascii_map):
        b = tok.encode("ascii")
        if b not in seen:
            seen.add(b)
            out.append((b, True))
    i = 0
    n = len(raw)
    while i < n:
        if not (0x20 <= raw[i] <= 0x7E):
            i += 1
            continue
        j = i
        while j < n and (0x20 <= raw[j] <= 0x7E or raw[j] in (0x09, 0x0A, 0x0D)):
            j += 1
        chunk = raw[i:j]
        if len(chunk) >= MIN_UNFRAMED_CHARS and chunk not in seen:
            seen.add(chunk)
            out.append((chunk, False))
        i = j + 1
    return out


def pack_bits_v2(bits: np.ndarray, msb_first: bool) -> bytes:
    bits = np.asarray(bits, dtype=np.uint8).ravel()
    n = (bits.size // 8) * 8
    if n == 0:
        return b""
    grouped = bits[:n].reshape(-1, 8)
    if msb_first:
        weights = np.array([128, 64, 32, 16, 8, 4, 2, 1], dtype=np.uint16)
    else:
        weights = np.array([1, 2, 4, 8, 16, 32, 64, 128], dtype=np.uint16)
    return (grouped.astype(np.uint16) * weights).sum(axis=1).astype(np.uint8).tobytes()


def extract_bits_v2(image: np.ndarray, layout) -> np.ndarray:
    pix = image.reshape(-1, image.shape[2])
    bit = int(layout["bit"])
    walk = layout["walk"]
    mask = np.uint8(1 << bit)

    def ch(idx: int) -> np.ndarray:
        return ((pix[:, idx] & mask) >> bit).astype(np.uint8)

    index = {"r": 0, "g": 1, "b": 2}
    if walk in index:
        return ch(index[walk])
    r, g, b = ch(0), ch(1), ch(2)
    if walk == "rgb":
        out = np.empty(r.size * 3, dtype=np.uint8)
        out[0::3] = r
        out[1::3] = g
        out[2::3] = b
        return out
    return np.concatenate([r, g, b])


def _buffers(n: int, seed: int) -> list[bytes]:
    rng = np.random.default_rng(seed)
    text = np.frombuffer(b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghij0123456789_:./=+- \t\n\r{}", dtype=np.uint8)
    out: list[bytes] = [
        b"",
        b"\x00",
        b"abcdefg",
        b"abcdefgh",
        b"\tabcdefgh",
        b"abc\tdefgh\n",
        b"\xffabcdefgh\xff",
        b"INV_WM:LEFT_EYE:2026",
        b"\x01INV_WM:LEFT_EYE:2026\x00tail",
        b"PTQ:B7C",
        b"\x05\x00\x00\x00hello world and more",
        b"a" * 5000,
        b"x" * 4096 + b"\x00" + b"y" * 4097,
        bytes(range(256)) * 3,
    ]
    for i in range(n):
        size = int(rng.integers(1, 600))
        mode = i % 4
        if mode == 0:
            buf = rng.integers(0, 256, size=size, dtype=np.uint8)
        elif mode == 1:
            buf = text[rng.integers(0, text.size, size=size)]
        else:
            buf = rng.integers(0, 256, size=size, dtype=np.uint8)
            mask = rng.random(size) < (0.85 if mode == 2 else 0.97)
            buf = np.where(mask, text[rng.integers(0, text.size, size=size)], buf).astype(np.uint8)
        out.append(buf.tobytes())
    return out


def test_token_patterns_are_the_same_expression() -> None:
    assert score._TOKEN_FIND.pattern == _TOKEN_FIND_V2.pattern
    assert score._TOKEN_FIND_BYTES.pattern == _TOKEN_FIND_V2.pattern.encode("ascii")


def test_strings_match_the_byte_loop() -> None:
    for raw in _buffers(1500, 11):
        for min_len, limit in ((8, 400), (4, 400), (8, 3), (1, 400)):
            assert extract_strings(raw, min_len, limit) == strings_v2(raw, min_len, limit), (raw[:40], min_len, limit)


def test_strings_long_run_split_and_limit() -> None:
    raw = b"q" * 10000 + b"\x00" + b"".join(b"word%05d\x00" % i for i in range(900))
    assert extract_strings(raw) == strings_v2(raw)
    assert len(extract_strings(raw)) == 400


def test_run_candidates_match_the_byte_loop() -> None:
    for raw in _buffers(3000, 12):
        assert score.extract_run_candidates(raw) == run_candidates_v2(raw), raw[:60]
        assert score.split_frames(raw) == split_frames_v2(raw)
        assert score._printable_prefix_bytes(raw) == printable_prefix_v2(raw)


@pytest.mark.parametrize("msb_first", [True, False])
def test_pack_bits_matches_the_weight_sum(msb_first: bool) -> None:
    rng = np.random.default_rng(13)
    for size in (0, 1, 7, 8, 9, 63, 64, 65, 4096, 10001):
        bits = rng.integers(0, 2, size=size, dtype=np.uint8)
        assert lsb.pack_bits(bits, msb_first) == pack_bits_v2(bits, msb_first)


def test_bit_reverse_table_turns_msb_pack_into_lsb_pack() -> None:
    rng = np.random.default_rng(14)
    bits = rng.integers(0, 2, size=8000, dtype=np.uint8)
    assert lsb.pack_bits(bits, True).translate(lsb.BIT_REVERSE) == pack_bits_v2(bits, False)
    assert len(set(lsb.BIT_REVERSE)) == 256


def test_extract_bits_matches_for_every_layout() -> None:
    rng = np.random.default_rng(15)
    for shape in ((7, 5, 3), (32, 32, 3), (16, 24, 4)):
        image = rng.integers(0, 256, size=shape, dtype=np.uint8)
        for layout in LSB_LAYOUTS:
            got = lsb.extract_bits(image, layout)
            want = extract_bits_v2(image, layout)
            assert got.dtype == np.uint8 and np.array_equal(got, want), (shape, layout["id"])
