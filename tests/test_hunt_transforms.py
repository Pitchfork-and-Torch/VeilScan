"""v3 layered decode: encodings stacked on a carrier, and no flags minted from noise."""

from __future__ import annotations

import base64
import re

import numpy as np
import pytest

from hunt_helpers import cover, methods
from veilscan.hunt import gym_plants as gp
from veilscan.hunt.flags import compile_flag_re
from veilscan.hunt.pipeline import hunt_bytes
from veilscan.hunt.transforms import encoded_shape, ladder, xor_scan

CRE = compile_flag_re(None)
ENCODINGS = ("base64", "base64-twice", "base32", "base85", "hex", "binary", "decimal", "url", "rot13", "rot47", "reversed")


@pytest.mark.parametrize("how", ENCODINGS)
def test_ladder_decodes_each_encoding(how: str) -> None:
    flag = "FLAG{ladder-" + how + "}"
    text = gp.encode_text(flag, how)
    assert flag not in text
    found = ladder(text.encode("ascii"), CRE)
    assert any(flag in d.flags for d in found), how
    best = next(d for d in found if flag in d.flags)
    assert 1 <= len(best.chain) <= 3


@pytest.mark.parametrize(
    "how,carrier",
    [("base64", "png-text"), ("base32", "jpeg-com"), ("hex", "png-trailing"), ("binary", "png-ztxt"), ("url", "png-itxt"), ("rot47", "jpeg-com"), ("base64-twice", "text")],
)
def test_hunt_reads_encoded_text_in_a_carrier(how: str, carrier: str) -> None:
    flag = "FLAG{carried-" + how + "}"
    data = gp.plant_encoded(cover(7), flag, how, carrier)
    assert flag.encode("ascii") not in data
    result = hunt_bytes(data)
    assert flag in result.flags
    decoded = [f for f in result.findings if f.family == "transform"]
    assert decoded and decoded[0].flag_hit
    # A decoded string run has no parent finding: the run itself is not reported.
    assert decoded[0].parent or decoded[0].extra["origin"] == "strings/ascii-run"
    assert len(decoded[0].chain) >= 2


def test_three_layer_chain_and_depth_limit() -> None:
    flag = "FLAG{three-layers}"
    three = base64.b64encode(base64.b32encode(flag.encode()).hex().encode())
    found = ladder(three, CRE)
    assert any(flag in d.flags and d.chain == ("base64", "hex", "base32") for d in found)
    four = base64.b64encode(three)
    assert not any(flag in d.flags for d in ladder(four, CRE))
    assert any(flag in d.flags for d in ladder(four, CRE, max_depth=4))


def test_ladder_mints_nothing_from_noise() -> None:
    rng = np.random.default_rng(99)
    for _ in range(300):
        raw = rng.integers(0, 256, size=int(rng.integers(8, 400)), dtype=np.uint8).tobytes()
        assert ladder(raw, CRE) == []
        assert ladder(base64.b64encode(raw), CRE) == []
        assert ladder(raw.hex().encode(), CRE) == []
    words = b"the quick brown fox jumps over the lazy dog and keeps running " * 4
    assert ladder(words, CRE) == []


def test_ladder_node_cap_bounds_work() -> None:
    text = base64.b64encode(b"x" * 3000)
    assert len(ladder(text, CRE, max_nodes=4)) <= 4


def test_decoded_file_is_returned_for_a_nested_hunt() -> None:
    from hunt_helpers import png_bytes

    inner = png_bytes(cover(8, 32))
    found = ladder(base64.b64encode(inner), CRE)
    assert any(d.data == inner and d.flags == () for d in found)


def test_xor_scan_finds_single_byte_key() -> None:
    flag = "FLAG{xor-key}"
    body = f"prefix {flag} suffix".encode()
    enc = bytes(b ^ 0x37 for b in body)
    assert flag.encode() not in enc
    found = xor_scan(enc, CRE)
    assert [d.chain for d in found if flag in d.flags] == [("xor:0x37",)]
    rng = np.random.default_rng(5)
    assert xor_scan(rng.integers(0, 256, size=65536, dtype=np.uint8).tobytes(), CRE) == []


def test_xor_trailing_payload_in_a_png() -> None:
    flag = "FLAG{xor-trailing}"
    data = gp.plant_xor_trailing(cover(9), flag)
    assert flag.encode() not in data
    result = hunt_bytes(data)
    assert flag in result.flags
    assert "transform/xor:0x5a" in methods(result)


def test_custom_flag_pattern_reaches_the_ladder() -> None:
    flag = "EVENT{custom-prefix}"
    data = gp.plant_encoded(cover(10), flag, "base64", "png-text")
    assert hunt_bytes(data).flags == []
    assert flag in hunt_bytes(data, flag_re=r"EVENT\{[^}]+\}").flags


def test_encoded_shape_gate() -> None:
    assert encoded_shape(base64.b64encode(b"FLAG{shape-gate-base64}").decode())
    assert encoded_shape(b"FLAG{shape-gate-hex}".hex())
    assert not encoded_shape("Photoshop")
    assert not encoded_shape("abcdefghijklmnopqrstuvwxyz")
    assert re.fullmatch(r"[A-Z2-7=]+", base64.b32encode(b"FLAG{shape-gate-b32}x").decode())
