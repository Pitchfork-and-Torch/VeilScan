"""Techniques the blind set showed hunt could not read, each planted here by hand.

The published blind number is the one from the frozen commit. These tests cover
the code written after that run: diagonal LSB walks, readable text at the start
of a bit stream, BMP rows past the declared height, PDF text drawn in white, and
PNG text that an editor writes on its own.
"""

from __future__ import annotations

import io

import numpy as np
from PIL import Image
from PIL.PngImagePlugin import PngInfo

from hunt_helpers import cover, hit_methods, methods, png_bytes
from veilscan.hunt import tiers
from veilscan.hunt.gym import _plant_bmp_height, _plant_diagonal
from veilscan.hunt.image import bmp_hidden_rows
from veilscan.hunt.payloads import leading_text
from veilscan.hunt.pdf import _white_text, assemble_pdf, plant_pdf_white
from veilscan.hunt.pipeline import hunt_bytes
from veilscan.decode.embed_text import embed_text_array

EVENT_RE = r"EVENT\{[^\r\n]{1,256}?\}"


def _bmp(rgb: np.ndarray) -> bytes:
    buf = io.BytesIO()
    Image.fromarray(rgb).save(buf, format="BMP")
    return buf.getvalue()


def test_diagonal_blue_lsb_gives_the_flag() -> None:
    data = _plant_diagonal(cover(71, 320), "FLAG{diagonal-blue}", cycle=False)
    res = hunt_bytes(data)
    assert res.flags == ["FLAG{diagonal-blue}"]
    assert any(f.method == "b-b0-msb-diag" for f in res.hits())


def test_diagonal_channel_cycle_gives_the_flag() -> None:
    data = _plant_diagonal(cover(72, 320), "FLAG{diagonal-cycle}", cycle=True)
    res = hunt_bytes(data)
    assert res.flags == ["FLAG{diagonal-cycle}"]
    assert any(f.method == "cyc-b0-msb-diag" for f in res.hits())


def test_diagonal_text_without_a_known_prefix_is_reported_as_text() -> None:
    note = "Steganography hides a message in plain sight. EVENT{on-the-diagonal}"
    data = _plant_diagonal(cover(73, 640), note, cycle=False)
    res = hunt_bytes(data)
    assert res.flags == []
    found = [f for f in res.hits() if f.family == "zsteg" and f.method == "b-b0-msb-diag"]
    assert found and found[0].text.startswith(note)
    assert hunt_bytes(data, flag_re=EVENT_RE).flags == ["EVENT{on-the-diagonal}"]


def test_clean_png_has_no_diagonal_or_text_hit() -> None:
    for seed, style in ((74, "photo"), (75, "sine"), (76, "texture")):
        res = hunt_bytes(png_bytes(cover(seed, 256, style)))
        assert res.status() == "empty", (style, hit_methods(res))


def test_leading_text_rule() -> None:
    assert leading_text(b"The quick brown fox jumps over the lazy dog\x00\x01") == "The quick brown fox jumps over the lazy dog"
    assert leading_text(b"U" * 200) is None  # a flat plane with alternating bits
    assert leading_text(b"3f" * 100) is None  # a periodic plane
    assert leading_text(b"short sentence here\x00") is None  # under 24 bytes
    assert leading_text(b"\x00The quick brown fox jumps over the lazy dog") is None  # not at the start
    assert leading_text(b"!@#$%^&*()_+-=[]{};':,./<>?!@#$%^&*()") is None  # not prose
    rng = np.random.default_rng(5)
    assert all(leading_text(rng.integers(0, 256, 512, dtype=np.uint8).tobytes()) is None for _ in range(2000))


def test_bmp_rows_past_the_declared_height() -> None:
    hidden = embed_text_array(cover(77, 96)[:24], "FLAG{bmp-rows}", layout_id="r-bit0-msb")
    data = _plant_bmp_height(cover(78, 96), hidden)
    with Image.open(io.BytesIO(data)) as im:
        assert im.size == (96, 96)
    width, height, extra, rows, full = bmp_hidden_rows(data, 10**8)
    assert (width, height, extra) == (96, 96, 24)
    assert np.array_equal(rows, hidden) and full.shape == (120, 96, 3)
    res = hunt_bytes(data)
    assert res.flags == ["FLAG{bmp-rows}"]
    rows_hit = [f for f in res.hits() if f.method == "bmp-hidden-rows"]
    assert rows_hit and rows_hit[0].extra["recovered"] == [96, 120]
    assert any(f.parent == rows_hit[0].id for f in res.findings if f.flag_hit)


def test_bmp_without_extra_rows_has_no_structure_finding() -> None:
    clean = _bmp(cover(79, 96))
    assert bmp_hidden_rows(clean, 10**8) is None
    assert hunt_bytes(clean).status() == "empty"
    # Zero padding after the pixel data is not hidden rows.
    assert bmp_hidden_rows(clean + b"\x00" * (96 * 3 * 4), 10**8) is None
    # Too many pixels for the budget: not decoded.
    tall = _plant_bmp_height(cover(80, 96), cover(81, 96)[:24])
    assert bmp_hidden_rows(tall, 96 * 100) is None
    assert bmp_hidden_rows(b"BM" + b"\x00" * 10, 10**8) is None


def test_pdf_white_fill_text_is_joined_in_drawing_order() -> None:
    res = hunt_bytes(plant_pdf_white("FLAG{white-on-white}"))
    assert res.flags == ["FLAG{white-on-white}"]
    found = [f for f in res.findings if f.method == "white-text"]
    assert found and found[0].text == "FLAG{white-on-white}" and found[0].tier == "hit"


def test_pdf_white_text_without_a_flag_is_info() -> None:
    res = hunt_bytes(plant_pdf_white("EVENT{white}"))
    found = [f for f in res.findings if f.method == "white-text"]
    assert found and found[0].tier == "info" and found[0].text == "EVENT{white}"
    assert res.status() == "empty"
    assert hunt_bytes(plant_pdf_white("EVENT{white}"), flag_re=EVENT_RE).flags == ["EVENT{white}"]


def test_white_text_reader_follows_fill_and_graphics_state() -> None:
    assert _white_text(b"BT 1 g (a) Tj 0 g (b) Tj 1 1 1 rg (c) Tj 0 0 0 rg (d) Tj 0 0 0 0 k (e) Tj ET") == "ace"
    assert _white_text(b"q 1 g BT (in) Tj ET Q BT (out) Tj ET") == "in"
    assert _white_text(b"1 g BT [(s)-4(pl)10(it)] TJ ET") == "split"
    assert _white_text(b"0.5 g BT (grey) Tj ET 1 G BT (stroke only) Tj ET") == ""
    assert _white_text(b"1 g % (comment) Tj\nBT (x) Tj ET") == "x"
    assert _white_text(b"1 g BT (unclosed") == ""


def test_pdf_with_a_white_title_on_a_dark_banner_is_empty() -> None:
    ops = (
        b"0.1 0.2 0.4 rg 0 120 300 24 re f BT /F1 12 Tf 1 g 20 126 Td (Quarterly note) Tj ET "
        b"BT 0 g /F1 12 Tf 20 100 Td (Sales rose in the north.) Tj ET"
    )
    objects = [
        b"<< /Type /Catalog /Pages 2 0 R >>",
        b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 144] /Contents 4 0 R >>",
        b"<< /Length %d >>\nstream\n" % len(ops) + ops + b"\nendstream",
        b"<< /Title (Quarterly note) >>",
    ]
    blob, _xref = assemble_pdf(objects)
    res = hunt_bytes(blob)
    assert res.status() == "empty", hit_methods(res)
    assert "pdf/white-text" in methods(res)


def _png_with_text(pairs: list[tuple[str, str, bool]]) -> bytes:
    meta = PngInfo()
    for key, text, packed in pairs:
        meta.add_text(key, text, zip=packed)
    buf = io.BytesIO()
    Image.fromarray(cover(82, 64)).save(buf, format="PNG", pnginfo=meta)
    return buf.getvalue()


def test_png_text_an_editor_writes_is_info() -> None:
    body = bytes(range(256)) * 3
    rows = "\n".join(body.hex()[k : k + 72] for k in range(0, 2 * len(body), 72))
    profile = f"\nexif\n{len(body):8d}\n{rows}\n"
    assert tiers.RAW_PROFILE.fullmatch(profile)
    data = _png_with_text(
        [("Comment", "Created with GIMP", False), ("Raw profile type exif", profile, True), ("Raw profile type iptc", profile.replace("exif", "iptc"), True)]
    )
    res = hunt_bytes(data)
    assert res.status() == "empty", hit_methods(res)
    assert res.to_json()["info_count"] >= 3


def test_png_text_a_person_writes_is_still_a_hit() -> None:
    res = hunt_bytes(_png_with_text([("Comment", "meet at the old mill", False)]))
    assert "container/png-tEXt:Comment" in hit_methods(res)
    res = hunt_bytes(_png_with_text([("Raw profile type exif", "the key is under the mat", False)]))
    assert "container/png-tEXt:Raw profile type exif" in hit_methods(res)
    res = hunt_bytes(_png_with_text([("Comment", "Created with GIMP. FLAG{after-the-stock-line}", False)]))
    assert res.flags == ["FLAG{after-the-stock-line}"]


def test_exif_tag_with_nothing_to_read_is_standard() -> None:
    assert tiers.exif_tag_is_standard("exif:20752", "\x01")
    assert tiers.exif_tag_is_standard("UserComment", "   ")
    assert not tiers.exif_tag_is_standard("UserComment", "meet at nine")
