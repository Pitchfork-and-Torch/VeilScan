"""Shared keyless-decode vectors. The engine and any second decoder are held to one manifest."""

from __future__ import annotations

import hashlib
import json
import subprocess
import sys
from pathlib import Path

import pytest

from veilscan.decode import decode_bytes, decode_path
from veilscan.decode.container import HUNT_ONLY_KINDS, sniff_kind

ROOT = Path(__file__).resolve().parents[1]
VECTORS = ROOT / "tests" / "vectors" / "decode"
MANIFEST = json.loads((VECTORS / "manifest.json").read_text(encoding="utf-8"))


def _check(row: dict) -> None:
    data = (VECTORS / row["name"]).read_bytes()
    assert hashlib.sha256(data).hexdigest() == row["sha256"], row["name"]
    result = decode_bytes(data)
    assert bool(result.found) == row["found"], row["name"]
    assert result.text == row["text"], row["name"]
    assert result.family == row["family"], row["name"]
    assert result.layout == row["layout"], row["name"]


@pytest.mark.parametrize("row", MANIFEST["vectors"], ids=[v["name"] for v in MANIFEST["vectors"]])
def test_vector_matches_manifest(row: dict) -> None:
    _check(row)


def test_clean_list_has_no_finds() -> None:
    assert len(MANIFEST["clean"]) >= 20
    for row in MANIFEST["clean"]:
        assert row["found"] is False
        _check(row)


def test_manifest_covers_the_listed_cases() -> None:
    rows = {v["name"]: v for v in MANIFEST["vectors"]}
    for name in ("png-text-key-flag.png", "png-text-key-secret.png", "png-text-key-hint.png", "png-text-key-comment.png", "jpeg-com.jpg", "lsb-framed-sentence.png"):
        assert rows[name]["found"] is True, name
    for name in ("lsb-short-token.png", "lsb-five-chars.png", "wav-info-note.wav", "clean.png"):
        assert rows[name]["found"] is False, name
    assert rows["png-text-key-flag.png"]["layout"] == "png-tEXt:Flag"
    assert rows["bitplane-qr-patch.png"]["family"] == "qr"
    on_disk = {p.relative_to(VECTORS).as_posix() for p in VECTORS.rglob("*") if p.is_file()}
    listed = {v["name"] for v in MANIFEST["vectors"]} | {c["name"] for c in MANIFEST["clean"]}
    assert on_disk == listed | {"manifest.json", "constants.json"}


def test_constants_file_matches_the_engine() -> None:
    sys.path.insert(0, str(ROOT / "scripts"))
    try:
        import export_decode_constants
    finally:
        sys.path.pop(0)
    on_disk = json.loads((VECTORS / "constants.json").read_text(encoding="utf-8"))
    assert on_disk == export_decode_constants.constants()
    assert on_disk["min_framed_chars"] == 6
    assert "flag" in on_disk["preferred_keys"] or "Flag" in on_disk["preferred_keys"]


def test_export_script_reproduces_the_manifest(tmp_path: Path) -> None:
    r = subprocess.run(
        [sys.executable, str(ROOT / "scripts" / "export_decode_vectors.py"), "--dest", str(tmp_path)],
        capture_output=True,
        text=True,
    )
    assert r.returncode == 0, r.stderr
    fresh = json.loads((tmp_path / "manifest.json").read_text(encoding="utf-8"))
    assert fresh == MANIFEST


def test_hunt_only_kinds_are_all_covered_by_a_refusal_test() -> None:
    # MP3 and FLAC refusals live in tests/test_compressed_audio.py.
    assert set(HUNT_ONLY_KINDS) == {"pdf", "wav", "zip", "gzip", "bzip2", "xz", "tar", "mp3", "flac"}


@pytest.mark.parametrize("kind", ["pdf", "wav", "zip", "gzip", "bzip2", "xz", "tar"])
def test_scan_and_decode_refuse_hunt_only_kinds(kind: str, tmp_path: Path) -> None:
    from typer.testing import CliRunner

    from hunt_helpers import cover
    from veilscan.api import analyze_path
    from veilscan.cli import app
    from veilscan.hunt import gym_plants as gp
    from veilscan.hunt.audio import plant_wav_lsb
    from veilscan.hunt.pdf import plant_pdf_info

    makers = {
        "pdf": lambda: plant_pdf_info("hello"),
        "wav": lambda: plant_wav_lsb("FLAG{refused-by-decode}"),
        "zip": lambda: gp.plant_zip_in_zip("FLAG{z}"),
        "gzip": lambda: gp._gzip(b"plain text " * 20),
        "bzip2": lambda: gp.plant_bzip2("FLAG{b}"),
        "xz": lambda: gp.plant_xz("FLAG{x}"),
        "tar": lambda: gp.plant_tar_member(cover(71), "FLAG{t}"),
    }
    data = makers[kind]()
    assert sniff_kind(data) == kind
    path = tmp_path / f"sample.{kind}"
    path.write_bytes(data)

    result = decode_path(path)
    assert result.found is False and result.kind == kind
    assert any("hunt target" in note for note in result.notes)
    with pytest.raises(ValueError, match="hunt target"):
        analyze_path(path)
    runner = CliRunner()
    scan = runner.invoke(app, ["scan", str(path)])
    assert scan.exit_code != 0 and "hunt" in scan.output.lower()
    decode = runner.invoke(app, ["decode", str(path), "--json"])
    assert decode.exit_code == 0, decode.output
    assert json.loads(decode.stdout)["found"] is False
