from pathlib import Path

import numpy as np
from PIL import Image

from veilscan.decode.embed_text import embed_text_patch
from veilscan.generators import synthetic_cover
from veilscan.locmap import build_location_map, render_location_overlay, save_location_overlay

MSG = "hello veil"


def test_location_map_marks_lsb_patch() -> None:
    cover = synthetic_cover(192, 192, np.random.default_rng(41), style="sine")
    marked = embed_text_patch(cover, MSG, x=90, y=40, w=70, h=42, layout_id="r-bit0-msb")
    loc = build_location_map(marked, grid=8)
    js = loc.to_json()
    assert js["grid_h"] == 8
    assert js["grid_w"] == 8
    assert len(js["scores"]) == 8
    assert len(js["scores"][0]) == 8
    assert set(js["channels"]) >= {"r", "g", "b", "luma"}
    assert js["regions"]
    overlay = render_location_overlay(marked, loc)
    assert overlay.shape == marked.shape
    assert overlay.dtype == np.uint8


def test_location_overlay_writes_png(tmp_path: Path) -> None:
    cover = synthetic_cover(96, 96, np.random.default_rng(42), style="photo")
    loc = build_location_map(cover, grid=6)
    dest = tmp_path / "overlay.png"
    save_location_overlay(dest, cover, loc)
    im = Image.open(dest)
    assert im.format == "PNG"
    assert im.size == (96, 96)


def test_decode_json_includes_location_map(tmp_path: Path) -> None:
    from veilscan.decode import decode_path

    cover = synthetic_cover(128, 128, np.random.default_rng(43), style="sine")
    marked = embed_text_patch(cover, MSG, x=20, y=24, w=70, h=42)
    src = tmp_path / "marked.png"
    Image.fromarray(marked).save(src)
    result = decode_path(src)
    assert result.location_map is not None
    assert result.location_map["regions"]
    assert result.payload is not None
    assert result.payload["present"] is False
