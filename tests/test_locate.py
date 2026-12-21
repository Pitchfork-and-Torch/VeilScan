from pathlib import Path

import numpy as np
from PIL import Image

from veilscan.api import analyze
from veilscan.decode import decode_bytes
from veilscan.decode.embed_text import embed_text_array
from veilscan.generators import synthetic_cover
from veilscan.hide import hide_bytes
from veilscan.locate import (
    LocationMap,
    build_location_map,
    merge_location_maps,
    render_location_chart,
    render_location_overlay,
    save_location_chart,
    save_location_overlay,
)


def _cover(seed: int = 41, size: int = 64) -> np.ndarray:
    return synthetic_cover(size, size, np.random.default_rng(seed), style="sine")


def test_location_map_has_grid_regions_and_channels() -> None:
    rgb = _cover()
    loc = build_location_map(rgb, text_found=True, regions=[(0, 0, 16, 8, "text", 1.0)])
    js = loc.to_json()
    assert js["schema_version"] == 1
    assert js["grid_shape"] == [16, 16]
    assert js["image_shape"] == [64, 64]
    assert len(js["grid"]) == 16
    assert len(js["grid"][0]) == 16
    assert 0.0 <= min(min(row) for row in js["grid"]) <= max(max(row) for row in js["grid"]) <= 1.0
    assert js["channels"]["r"] >= 0.0
    assert js["channels"]["g"] >= 0.0
    assert js["channels"]["b"] >= 0.0
    assert "lsb" in js["channels"]
    assert "watermark" in js["channels"]
    assert js["channels"]["text"] == 1.0
    assert any(r["kind"] == "text" for r in js["regions"])


def test_scan_and_decode_attach_location_map() -> None:
    from io import BytesIO

    rgb = embed_text_array(_cover(42), "The veil is in the pixels.")
    buf = BytesIO()
    Image.fromarray(rgb).save(buf, format="PNG")
    data = buf.getvalue()
    dec = decode_bytes(data)
    scan = analyze(rgb, detectors=["chi_square", "bitplane", "rs_analysis"])
    assert dec.location_map is not None
    assert scan.location_map is not None
    assert "location_map" not in dec.to_json()
    assert "location_map" in scan.to_json()
    assert dec.location_map["grid_shape"] == [16, 16]
    assert "lsb" in scan.location_map["channels"]
    vis = render_location_overlay(rgb, dec.location_map)
    chart = render_location_chart(scan.location_map)
    assert vis.shape[:2] == rgb.shape[:2]
    assert vis.dtype == np.uint8
    assert chart.shape[2] == 3
    assert chart.shape[0] >= 32 and chart.shape[1] >= 32


def test_hide_lsb_region_is_spatial() -> None:
    from io import BytesIO

    rgb = _cover(43, size=80)
    buf = BytesIO()
    Image.fromarray(rgb).save(buf, format="PNG")
    marked = hide_bytes(buf.getvalue(), "hello veilscan hide", method="lsb")
    dec = decode_bytes(marked)
    assert dec.found
    assert dec.location_map is not None
    kinds = {r["kind"] for r in dec.location_map["regions"]}
    assert "text" in kinds or "lsb" in kinds
    vis = render_location_overlay(rgb, dec.location_map)
    assert vis.shape == (80, 80, 3)


def test_overlay_and_chart_save(tmp_path: Path) -> None:
    rgb = _cover(44)
    loc = build_location_map(rgb, heatmap=np.linspace(0, 1, 64 * 64).reshape(64, 64))
    overlay = tmp_path / "overlay.png"
    chart = tmp_path / "chart.png"
    save_location_overlay(overlay, rgb, loc)
    save_location_chart(chart, loc)
    ov = Image.open(overlay)
    ch = Image.open(chart)
    assert ov.size == (64, 64)
    assert ch.size[0] >= 32 and ch.size[1] >= 32


def test_merge_location_maps_takes_max() -> None:
    a = LocationMap(
        grid=[[0.2, 0.1], [0.0, 0.4]],
        grid_h=2,
        grid_w=2,
        image_h=8,
        image_w=8,
        channels={"lsb": 0.2, "text": 0.0},
    )
    b = LocationMap(
        grid=[[0.1, 0.9], [0.3, 0.1]],
        grid_h=2,
        grid_w=2,
        image_h=8,
        image_w=8,
        channels={"lsb": 0.1, "text": 1.0},
    )
    merged = merge_location_maps(a, b)
    assert merged is not None
    js = merged.to_json()
    assert js["grid"][0][1] == 0.9
    assert js["channels"]["text"] == 1.0
    assert js["channels"]["lsb"] == 0.2
