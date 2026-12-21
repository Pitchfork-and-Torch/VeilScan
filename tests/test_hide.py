from io import BytesIO
from pathlib import Path

import numpy as np
from PIL import Image
from typer.testing import CliRunner

from veilscan.api import analyze_path
from veilscan.cli import app
from veilscan.decode import decode_bytes, decode_path
from veilscan.generators import synthetic_cover
from veilscan.hide import HideError, hide_bytes, hide_path

MSG = "The veil is in the pixels."
runner = CliRunner()
FAST = 200


def _cover(seed: int = 21, size: int = 64) -> np.ndarray:
    return synthetic_cover(size, size, np.random.default_rng(seed), style="sine")


def _png(rgb: np.ndarray) -> bytes:
    buf = BytesIO()
    Image.fromarray(rgb).save(buf, format="PNG", optimize=False, compress_level=6)
    return buf.getvalue()


def _bmp(rgb: np.ndarray) -> bytes:
    buf = BytesIO()
    Image.fromarray(rgb).save(buf, format="BMP")
    return buf.getvalue()


def _tiff(rgb: np.ndarray) -> bytes:
    buf = BytesIO()
    Image.fromarray(rgb).save(buf, format="TIFF")
    return buf.getvalue()


def test_hide_lsb_png_roundtrip() -> None:
    marked = hide_bytes(_png(_cover()), MSG, method="lsb")
    result = decode_bytes(marked)
    assert result.found
    assert result.text == MSG
    assert result.family == "lsb"
    assert result.location_map is not None
    assert result.location_map["channels"]["lsb"] >= 0.0
    assert result.location_map["grid_shape"] == [16, 16]


def test_hide_lsb_bmp_and_tiff_roundtrip() -> None:
    msg = "hello veilscan hide"
    bmp = hide_bytes(_bmp(_cover(22)), msg, method="lsb")
    tif = hide_bytes(_tiff(_cover(23)), msg, method="lsb")
    rb = decode_bytes(bmp)
    rt = decode_bytes(tif)
    assert rb.found and rb.text == msg
    assert rt.found and rt.text == msg
    assert rb.kind == "bmp"
    assert rt.kind == "tiff"


def test_hide_png_chunk_roundtrip() -> None:
    marked = hide_bytes(_png(_cover(24)), MSG, method="png-chunk")
    assert b"tEXt" in marked
    result = decode_bytes(marked)
    assert result.found
    assert result.text == MSG
    assert result.family == "container"


def test_hide_trailer_png_and_generic_file() -> None:
    png = hide_bytes(_png(_cover(25)), MSG, method="trailer")
    blob = hide_bytes(b"not-an-image-payload", MSG, method="trailer")
    rp = decode_bytes(png)
    rb = decode_bytes(blob)
    assert rp.found and rp.text == MSG
    assert rp.family == "hide"
    assert rb.found and rb.text == MSG
    assert rb.family == "hide"
    assert MSG.encode("utf-8") in blob


def test_hide_trailer_on_hunt_only_wav() -> None:
    wav = b"RIFF\x24\x00\x00\x00WAVEfmt " + b"\x00" * 20
    marked = hide_bytes(wav, MSG, method="trailer")
    result = decode_bytes(marked)
    assert result.found
    assert result.text == MSG
    assert result.kind == "wav"


def test_hide_encrypted_lsb_png_chunk_trailer() -> None:
    secret = "correct horse"
    cover = _png(_cover(26, size=96))
    lsb = hide_bytes(cover, MSG, method="lsb", passphrase=secret, iterations=FAST)
    chunk = hide_bytes(cover, MSG, method="png-chunk", passphrase=secret, iterations=FAST)
    trail = hide_bytes(b"keep-the-head", MSG, method="trailer", passphrase=secret, iterations=FAST)
    assert decode_bytes(lsb).found is False
    assert decode_bytes(chunk).found is False
    assert decode_bytes(trail).found is False
    assert decode_bytes(lsb, passphrase=secret).text == MSG
    assert decode_bytes(chunk, passphrase=secret).text == MSG
    assert decode_bytes(trail, passphrase=secret).text == MSG
    assert decode_bytes(lsb, passphrase="wrong").found is False
    assert b"vsHd" in chunk


def test_hide_auto_lossless_uses_lsb() -> None:
    marked = hide_bytes(_png(_cover(27)), MSG, method="auto")
    result = decode_bytes(marked)
    assert result.found
    assert result.family == "lsb"
    assert result.text == MSG


def test_hide_rejects_empty_and_lsb_on_jpeg() -> None:
    jpeg = BytesIO()
    Image.fromarray(_cover(28)).save(jpeg, format="JPEG", quality=90)
    try:
        hide_bytes(jpeg.getvalue(), MSG, method="lsb")
        raise AssertionError("jpeg lsb should fail")
    except HideError as exc:
        assert "lossless" in str(exc).lower()
    try:
        hide_bytes(_png(_cover(29)), "", method="lsb")
        raise AssertionError("empty message should fail")
    except HideError as exc:
        assert "empty" in str(exc).lower()
    try:
        hide_bytes(_png(_cover(30)), MSG, method="nope")
        raise AssertionError("unknown method should fail")
    except HideError:
        pass


def test_hide_cli_and_decode_cli(tmp_path: Path) -> None:
    src = tmp_path / "cover.png"
    out = tmp_path / "hidden.png"
    Image.fromarray(_cover(31)).save(src)
    r0 = runner.invoke(app, ["hide", str(src), str(out), "--message", MSG, "--method", "lsb"])
    assert r0.exit_code == 0, r0.output
    r1 = runner.invoke(app, ["decode", str(out), "--json", "--no-report"])
    assert r1.exit_code == 0, r1.output
    assert MSG in r1.stdout
    got = decode_path(out)
    assert got.text == MSG
    scan = analyze_path(out, detectors=["chi_square", "bitplane", "rs_analysis"])
    js = scan.to_json()
    assert "location_map" in js
    loc = js["location_map"]
    assert loc["schema_version"] == 1
    assert loc["grid_shape"] == [16, 16]
    assert "lsb" in loc["channels"]
    assert "r" in loc["channels"]
    overlay = tmp_path / "map.png"
    chart = tmp_path / "chart.png"
    r2 = runner.invoke(
        app,
        ["scan", str(out), "--json", "--map", str(overlay), "--map-chart", str(chart)],
    )
    assert r2.exit_code == 0, r2.output
    assert overlay.is_file() and overlay.stat().st_size > 32
    assert chart.is_file() and chart.stat().st_size > 32


def test_hide_cli_encrypted_passphrase(tmp_path: Path) -> None:
    src = tmp_path / "cover.png"
    out = tmp_path / "hidden.png"
    Image.fromarray(_cover(32, size=96)).save(src)
    r0 = runner.invoke(
        app,
        [
            "hide",
            str(src),
            str(out),
            "--message",
            MSG,
            "--method",
            "trailer",
            "--passphrase",
            "unit-test-key",
        ],
    )
    assert r0.exit_code == 0, r0.output
    locked = runner.invoke(app, ["decode", str(out), "--json", "--no-report"])
    assert locked.exit_code == 0, locked.output
    assert MSG not in locked.stdout
    opened = runner.invoke(
        app,
        ["decode", str(out), "--json", "--no-report", "--passphrase", "unit-test-key"],
    )
    assert opened.exit_code == 0, opened.output
    assert MSG in opened.stdout


def test_hide_cli_requires_message(tmp_path: Path) -> None:
    src = tmp_path / "cover.png"
    Image.fromarray(_cover(33)).save(src)
    r = runner.invoke(app, ["hide", str(src), str(tmp_path / "out.png")])
    assert r.exit_code == 2
    assert "message" in (r.stdout + r.stderr).lower()


def test_hide_path_writes_file(tmp_path: Path) -> None:
    src = tmp_path / "in.png"
    dest = tmp_path / "out.png"
    Image.fromarray(_cover(34)).save(src)
    hide_path(src, dest, MSG, method="png-chunk")
    assert dest.is_file()
    assert decode_path(dest).text == MSG
