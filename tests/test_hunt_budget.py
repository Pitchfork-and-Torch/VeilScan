"""v3 hunt budget: one file never costs more than the configured work, and every cap is named."""

from __future__ import annotations

import dataclasses
import gzip
import io
import struct
import time
import zipfile
from pathlib import Path

import pytest
import yaml
from typer.testing import CliRunner

from hunt_helpers import MIB, before_iend, cover, jpeg_bytes, png_bytes, png_chunk, skipped, zeros_deflated
from veilscan.cli import app
from veilscan.hunt import budget as budget_mod
from veilscan.hunt.budget import HuntBudget
from veilscan.hunt.gym import plant_bitplane_qr
from veilscan.hunt.pipeline import hunt_bytes, hunt_path

PIXEL_FLAG = "FLAG{pixels-still-run}"


@pytest.fixture(scope="module")
def qr_png() -> bytes:
    return plant_bitplane_qr(cover(41, 128), PIXEL_FLAG)


@pytest.fixture(scope="module")
def bomb() -> bytes:
    return zeros_deflated(64 * MIB)


def test_yaml_equals_fallback() -> None:
    loaded = yaml.safe_load(budget_mod.config_path().read_text(encoding="utf-8"))
    assert loaded == budget_mod._FALLBACK


def test_override_rejects_unknown_limit() -> None:
    assert HuntBudget.load(wall_ms=5).wall_ms == 5
    with pytest.raises(KeyError):
        HuntBudget.load(max_nonsense=1)


@pytest.mark.parametrize("tag,head", [(b"zTXt", b"Comment\x00\x00"), (b"iTXt", b"Comment\x00\x01\x00\x00\x00")])
def test_text_chunk_bomb_keeps_pixel_passes(qr_png: bytes, bomb: bytes, tag: bytes, head: bytes) -> None:
    data = before_iend(qr_png, png_chunk(tag, head + bomb))
    t0 = time.perf_counter()
    result = hunt_bytes(data)
    assert time.perf_counter() - t0 < 5.0
    assert PIXEL_FLAG in result.flags
    assert result.complete is False
    assert any("inflate cap" in row for row in skipped(result))
    assert not any("pixel load failed" in note for note in result.notes)


def test_jpeg_with_flipped_height_is_bounded() -> None:
    jpg = jpeg_bytes(cover(42, 64), quality=85)
    sof = jpg.find(b"\xff\xc0")
    assert sof > 0
    bad = jpg[: sof + 5] + struct.pack(">H", 34112) + jpg[sof + 7 :]
    t0 = time.perf_counter()
    result = hunt_bytes(bad)
    assert time.perf_counter() - t0 < 2.0
    assert result.complete is False
    assert any(row.startswith("pixel passes") for row in skipped(result))
    assert any(note.startswith("budget:") for note in result.notes)


def test_declared_size_over_max_pixels_skips_pixels(qr_png: bytes) -> None:
    body = struct.pack(">IIBBBBB", 60000, 60000, 8, 2, 0, 0, 0)
    bad = qr_png[:8] + png_chunk(b"IHDR", body) + qr_png[33:]
    t0 = time.perf_counter()
    result = hunt_bytes(bad)
    assert time.perf_counter() - t0 < 2.0
    assert result.complete is False
    assert any("max_pixels" in row for row in skipped(result))


def test_max_pixels_override_allows_and_refuses(qr_png: bytes) -> None:
    small = hunt_bytes(qr_png, budget=HuntBudget.load(max_pixels=1000))
    assert small.complete is False
    assert PIXEL_FLAG not in small.flags
    assert PIXEL_FLAG in hunt_bytes(qr_png).flags


def test_zip_member_count_and_size_caps() -> None:
    zb = io.BytesIO()
    with zipfile.ZipFile(zb, "w", zipfile.ZIP_DEFLATED) as zf:
        for k in range(400):
            zf.writestr(f"f{k}.txt", b"line %d\n" % k)
    result = hunt_bytes(zb.getvalue())
    assert result.complete is False
    assert any("member cap 256 of 400" in row for row in skipped(result))

    zb = io.BytesIO()
    with zipfile.ZipFile(zb, "w", zipfile.ZIP_DEFLATED) as zf:
        zf.writestr("big.bin", b"\x00" * (32 * MIB))
        zf.writestr("note.txt", "FLAG{small-member-still-read}")
    result = hunt_bytes(zb.getvalue())
    assert result.complete is False
    assert any("big.bin" in row and "inflate cap" in row for row in skipped(result))
    assert "FLAG{small-member-still-read}" in result.flags


def test_nested_zip_stops_at_depth_cap() -> None:
    blob = b"FLAG{below-the-depth-cap}\n"
    for k in range(8):
        zb = io.BytesIO()
        with zipfile.ZipFile(zb, "w", zipfile.ZIP_DEFLATED) as zf:
            zf.writestr(f"level{k}.zip" if k else "note.txt", blob)
        blob = zb.getvalue()
    result = hunt_bytes(blob)
    assert result.complete is False
    assert any("depth cap 3" in row for row in skipped(result))
    assert result.flags == []
    deeper = hunt_bytes(blob, budget=HuntBudget.unlimited())
    assert deeper.budget["limits"]["wall_ms"] is None


def test_gzip_and_pdf_bombs_are_capped(bomb: bytes) -> None:
    from veilscan.hunt.pdf import assemble_pdf

    gb = io.BytesIO()
    with gzip.GzipFile(fileobj=gb, mode="wb", mtime=0) as fh:
        fh.write(b"\x00" * (64 * MIB))
    result = hunt_bytes(gb.getvalue())
    assert result.complete is False
    assert any("gzip stream" in row for row in skipped(result))

    stream = b"<< /Length %d /Filter /FlateDecode >>\nstream\n" % len(bomb) + bomb + b"\nendstream"
    objs = [
        b"<< /Type /Catalog /Pages 2 0 R >>",
        b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 144] /Contents 4 0 R >>",
        stream,
    ]
    result = hunt_bytes(assemble_pdf(objs)[0])
    assert result.complete is False
    assert any("PDF Flate stream" in row for row in skipped(result))


def test_total_inflate_cap_spans_streams() -> None:
    zb = io.BytesIO()
    with zipfile.ZipFile(zb, "w", zipfile.ZIP_DEFLATED) as zf:
        for k in range(12):
            zf.writestr(f"m{k}.bin", bytes([k + 1]) * (7 * MIB))
    result = hunt_bytes(zb.getvalue())
    assert result.complete is False
    assert result.budget["spent"]["inflate_bytes"] <= result.budget["limits"]["max_total_inflate"]


def test_wall_budget_stops_between_passes(qr_png: bytes) -> None:
    result = hunt_bytes(qr_png, budget=HuntBudget.load(wall_ms=1))
    assert result.complete is False
    assert any("wall budget 1 ms" in row for row in skipped(result))
    assert result.to_json()["complete"] is False


def test_clean_file_is_complete() -> None:
    result = hunt_bytes(png_bytes(cover(3)))
    assert result.complete is True
    assert result.budget["skipped"] == []
    assert result.status() == "empty"


def test_input_read_cap(tmp_path: Path) -> None:
    path = tmp_path / "long.bin"
    path.write_bytes(b"\x01\x02\x03\x04" * 4096)
    result = hunt_path(path, budget=HuntBudget.load(max_input_bytes=1024))
    assert result.size == 1024
    assert result.complete is False
    assert any(row.startswith("input tail") for row in skipped(result))


def test_a_failing_pass_is_named_and_the_rest_run(qr_png: bytes, monkeypatch: pytest.MonkeyPatch) -> None:
    import veilscan.hunt.passes as passes

    passes.registered()

    def boom(ctx) -> None:
        raise RuntimeError("broken on purpose")

    patched = [dataclasses.replace(p, run=boom) if p.name == "chunks" else p for p in passes._REGISTRY]
    monkeypatch.setattr(passes, "_REGISTRY", patched)
    result = hunt_bytes(qr_png)
    assert result.complete is False
    assert any(row.startswith("pass chunks: error RuntimeError") for row in skipped(result))
    assert PIXEL_FLAG in result.flags


def test_cli_budget_options(tmp_path: Path, qr_png: bytes) -> None:
    path = tmp_path / "qr.png"
    path.write_bytes(qr_png)
    runner = CliRunner()
    r = runner.invoke(app, ["hunt", str(path), "--json", "--budget-ms", "1", "--no-report"])
    assert r.exit_code in (0, 2), r.stdout
    import json

    doc = json.loads(r.stdout)
    assert doc["complete"] is False
    assert doc["budget"]["limits"]["wall_ms"] == 1
    r = runner.invoke(app, ["hunt", str(path), "--json", "--no-budget", "--no-report"])
    doc = json.loads(r.stdout)
    assert doc["budget"]["limits"]["wall_ms"] is None
    assert PIXEL_FLAG in doc["flags"]
