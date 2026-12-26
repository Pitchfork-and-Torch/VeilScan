from io import BytesIO
from pathlib import Path

import numpy as np
from PIL import Image
from typer.testing import CliRunner

from veilscan.api import analyze_path
from veilscan.cli import app
from veilscan.decode import decode_bytes, decode_path
from veilscan.generators import synthetic_cover
from veilscan.hide import hide_bytes, hide_path, probe_hidden

MSG = "Meet at the north gate after dusk."
PASS = "correct horse battery"
runner = CliRunner()


def _cover(seed: int = 31, size: int = 96) -> np.ndarray:
    return synthetic_cover(size, size, np.random.default_rng(seed), style="sine")


def _save(path: Path, rgb: np.ndarray, fmt: str) -> Path:
    Image.fromarray(rgb).save(path, format=fmt)
    return path


def test_hide_lsb_png_roundtrip(tmp_path: Path) -> None:
    src = _save(tmp_path / "cover.png", _cover(31), "PNG")
    out = tmp_path / "hidden.png"
    hide_path(src, out, MSG, method="lsb")
    hidden = probe_hidden(out.read_bytes())
    assert hidden.present
    assert hidden.method == "lsb"
    assert hidden.text == MSG
    decoded = decode_path(out)
    assert decoded.found
    assert decoded.family == "hide"
    assert decoded.text == MSG
    scanned = analyze_path(out, detectors=["chi_square"])
    assert scanned.payload is not None
    assert scanned.payload["present"] is True
    assert scanned.payload["text"] == MSG
    assert scanned.location_map is not None
    assert scanned.location_map["grid_h"] >= 1
    assert "r" in scanned.location_map["channels"]


def test_hide_lsb_bmp_tiff_roundtrip(tmp_path: Path) -> None:
    cover = _cover(32)
    for fmt, name in (("BMP", "cover.bmp"), ("TIFF", "cover.tif")):
        src = _save(tmp_path / name, cover, fmt)
        out = tmp_path / f"hidden-{name}"
        hide_path(src, out, MSG, method="lsb")
        decoded = decode_path(out)
        assert decoded.found, name
        assert decoded.text == MSG
        scanned = analyze_path(out, detectors=["chi_square"])
        assert scanned.payload["present"] is True
        assert scanned.payload["text"] == MSG


def test_hide_png_chunk_roundtrip(tmp_path: Path) -> None:
    src = _save(tmp_path / "cover.png", _cover(33), "PNG")
    out = tmp_path / "chunk.png"
    hide_path(src, out, MSG, method="png-chunk")
    data = out.read_bytes()
    assert b"veHt" in data
    decoded = decode_bytes(data)
    assert decoded.found
    assert decoded.family == "hide"
    assert decoded.layout == "png-chunk"
    assert decoded.text == MSG
    scanned = analyze_path(out, detectors=["chi_square"])
    assert scanned.payload["method"] == "png-chunk"
    assert scanned.payload["text"] == MSG


def test_hide_trailer_general_file_roundtrip(tmp_path: Path) -> None:
    src = tmp_path / "notes.bin"
    src.write_bytes(b"plain carrier bytes for a general file\n" * 8)
    out = tmp_path / "notes-hidden.bin"
    hide_path(src, out, MSG, method="trailer")
    decoded = decode_path(out)
    assert decoded.found
    assert decoded.family == "hide"
    assert decoded.layout == "trailer"
    assert decoded.text == MSG
    scanned = analyze_path(out)
    assert scanned.payload["present"] is True
    assert scanned.payload["text"] == MSG
    assert scanned.present is False


def test_hide_encrypted_roundtrip(tmp_path: Path) -> None:
    src = _save(tmp_path / "cover.png", _cover(34), "PNG")
    out = tmp_path / "secret.png"
    hide_path(src, out, MSG, passphrase=PASS, method="lsb")
    locked = decode_path(out)
    assert locked.found is False
    assert locked.payload["present"] is True
    assert locked.payload["encrypted"] is True
    opened = decode_path(out, passphrase=PASS)
    assert opened.found
    assert opened.text == MSG
    wrong = decode_path(out, passphrase="wrong passphrase")
    assert wrong.found is False
    assert wrong.payload["present"] is True
    scanned = analyze_path(out, detectors=["chi_square"])
    assert scanned.payload["present"] is True
    assert scanned.payload["encrypted"] is True
    assert scanned.payload["text"] is None


def test_hide_cli_and_decode_cli(tmp_path: Path) -> None:
    src = _save(tmp_path / "cover.png", _cover(35), "PNG")
    out = tmp_path / "cli-hidden.png"
    planted = runner.invoke(app, ["hide", str(src), str(out), "--message", MSG, "--method", "lsb"])
    assert planted.exit_code == 0, planted.output
    decoded = runner.invoke(app, ["decode", str(out), "--json", "--no-report"])
    assert decoded.exit_code == 0, decoded.output
    assert MSG in decoded.stdout
    mapped = tmp_path / "map.png"
    scanned = runner.invoke(
        app,
        ["scan", str(out), "--json", "--detectors", "chi_square", "--map", str(mapped)],
    )
    assert scanned.exit_code == 0, scanned.output
    assert '"present": true' in scanned.stdout
    assert mapped.is_file()
    im = Image.open(mapped)
    assert im.format == "PNG"


def test_hide_does_not_invent_payload_on_clean_cover(tmp_path: Path) -> None:
    src = _save(tmp_path / "clean.png", _cover(36), "PNG")
    hidden = probe_hidden(src.read_bytes())
    assert hidden.present is False
    decoded = decode_path(src)
    assert decoded.found is False
    scanned = analyze_path(src, detectors=["chi_square"])
    assert scanned.payload["present"] is False


def test_hide_trailer_bytes_helper() -> None:
    blob, method = hide_bytes(b"carrier-bytes", MSG, method="trailer")
    assert method == "trailer"
    assert blob.startswith(b"carrier-bytes")
    hit = probe_hidden(blob)
    assert hit.text == MSG


def test_hide_cli_rejects_lsb_on_text(tmp_path: Path) -> None:
    src = tmp_path / "plain.txt"
    src.write_text("no pixels here", encoding="utf-8")
    out = tmp_path / "nope.txt"
    r = runner.invoke(app, ["hide", str(src), str(out), "--message", MSG, "--method", "lsb"])
    assert r.exit_code == 2
    assert "LSB" in (r.stdout + r.stderr)
