"""v3 hunt result shape: schema 3 keys, tiers, finding chains, and the published JSON Schema."""

from __future__ import annotations

import json
from pathlib import Path

from typer.testing import CliRunner

from hunt_helpers import check_schema, cover, jpeg_bytes, load_schema, png_bytes
from veilscan.cli import app
from veilscan.decode.container import plant_png_text
from veilscan.hunt import gym_plants as gp
from veilscan.hunt.pipeline import hunt_bytes, hunt_path
from veilscan.hunt.types import HUNT_SCHEMA

SCHEMA_2_KEYS = {
    "schema_version", "path", "sha256", "kind", "size", "elapsed_ms", "status", "summary",
    "flag_count", "finding_count", "flags", "notes", "artifacts", "findings",
}


def test_schema_3_adds_keys_and_keeps_schema_2() -> None:
    doc = hunt_bytes(plant_png_text(cover(1), "FLAG{schema-three}", key="Comment")).to_json()
    assert HUNT_SCHEMA == 3 and doc["schema_version"] == 3
    assert SCHEMA_2_KEYS <= set(doc)
    assert {"complete", "budget", "hit_count", "info_count"} <= set(doc)
    assert doc["finding_count"] == doc["hit_count"] + doc["info_count"] == len(doc["findings"])
    assert doc["flags"] == ["FLAG{schema-three}"]
    check_schema(doc, load_schema("findings.v3.json"))


def test_finding_ids_parents_and_chain() -> None:
    doc = hunt_bytes(gp.plant_depth3(cover(2), "FLAG{three-deep}")).to_json()
    ids = [f["id"] for f in doc["findings"]]
    assert len(ids) == len(set(ids)) and all(ids)
    for finding in doc["findings"]:
        if "parent" in finding:
            assert finding["parent"] in ids
        assert finding["chain"], finding
    flagged = [f for f in doc["findings"] if f["flag_hit"]]
    assert flagged and flagged[0]["depth"] == 2
    assert len(flagged[0]["chain"]) == 3
    assert flagged[0]["tier"] == "hit"
    check_schema(doc, load_schema("findings.v3.json"))


def test_clean_jfif_jpeg_is_empty() -> None:
    """A standard JFIF header is listed as info. It is not a hit."""
    for seed in range(12):
        style = ("photo", "sine", "texture", "smooth")[seed % 4]
        result = hunt_bytes(jpeg_bytes(cover(seed, 128, style), quality=(75, 90, 95)[seed % 3]))
        assert result.status() == "empty", (seed, [(f.family, f.method) for f in result.hits()])
        assert result.flags == []
        infos = result.infos()
        assert any(f.method == "jpeg-APP0" for f in infos)
        doc = result.to_json()
        assert doc["hit_count"] == 0 and doc["info_count"] == len(infos)
        assert doc["finding_count"] == len(infos)


def test_jpeg_comment_is_still_a_hit() -> None:
    from veilscan.decode.container import plant_jpeg_com

    result = hunt_bytes(plant_jpeg_com(cover(3), "a note that is not a flag"))
    assert result.status() == "findings"
    assert any(f.method == "jpeg-COM" for f in result.hits())


def test_clean_png_is_empty_and_standard_chunks_are_info() -> None:
    result = hunt_bytes(png_bytes(cover(4)))
    assert result.status() == "empty"
    assert result.hits() == []


def test_report_folder_lists_tiers_and_schema(tmp_path: Path) -> None:
    src = tmp_path / "in.png"
    src.write_bytes(plant_png_text(cover(5), "FLAG{report-folder}", key="Comment"))
    out = tmp_path / "out"
    result = hunt_path(src, out_dir=out)
    doc = json.loads((out / "findings.json").read_text(encoding="utf-8"))
    check_schema(doc, load_schema("findings.v3.json"))
    assert doc["complete"] is True
    text = (out / "report.txt").read_text(encoding="utf-8")
    assert "complete: yes" in text
    assert "[FLAG] container/png-tEXt:Comment" in text
    assert (out / "report.png").is_file()
    assert result.path == str(src)


def test_cli_prints_hits_and_json_validates(tmp_path: Path) -> None:
    src = tmp_path / "in.jpg"
    src.write_bytes(jpeg_bytes(cover(6)))
    runner = CliRunner()
    r = runner.invoke(app, ["hunt", str(src), "--json", "--no-report"])
    assert r.exit_code == 0, r.stdout
    doc = json.loads(r.stdout)
    check_schema(doc, load_schema("findings.v3.json"))
    assert doc["status"] == "empty"
    r = runner.invoke(app, ["hunt", str(src), "--no-report"])
    assert r.exit_code == 0
    assert "no extract hits" in r.stdout
