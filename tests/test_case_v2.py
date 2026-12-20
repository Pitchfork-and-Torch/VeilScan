"""v3 case: files are chosen by content, every file gets a row, and nothing is dropped unseen."""

from __future__ import annotations

import json
import shutil
from pathlib import Path

import pytest
from typer.testing import CliRunner

from hunt_helpers import check_schema, cover, jpeg_bytes, load_schema, png_bytes
from veilscan.cli import app
from veilscan.decode.container import plant_jpeg_com, plant_png_text, plant_png_ztxt
from veilscan.hunt import case as case_mod
from veilscan.hunt.audio import plant_wav_lsb
from veilscan.hunt.case import CASE_SCHEMA, hunt_case


def _rows(report: dict) -> dict[str, dict]:
    return {row["rel"]: row for row in report["files"]}


@pytest.fixture()
def folder(tmp_path: Path) -> Path:
    root = tmp_path / "evidence"
    (root / "a").mkdir(parents=True)
    (root / "b").mkdir()
    (root / "holiday.txt").write_bytes(plant_png_text(cover(51), "FLAG{misnamed-png}", key="Comment"))
    (root / "blob").write_bytes(plant_jpeg_com(cover(52), "FLAG{no-extension}"))
    (root / "song.mp3").write_bytes(plant_wav_lsb("FLAG{wav-named-mp3}"))
    (root / "a" / "photo.png").write_bytes(plant_png_ztxt(cover(53), "FLAG{same-stem-a}", key="Comment"))
    (root / "b" / "photo.png").write_bytes(plant_png_ztxt(cover(54), "FLAG{same-stem-b}", key="Comment"))
    (root / "copy-of-photo.png").write_bytes((root / "a" / "photo.png").read_bytes())
    (root / "clean.jpg").write_bytes(jpeg_bytes(cover(55)))
    (root / "notes.txt").write_text("FLAG{plain-text-file}\nnothing hidden, just notes\n", encoding="utf-8")
    (root / "empty.png").write_bytes(b"")
    (root / ".hidden.png").write_bytes(png_bytes(cover(56)))
    (root / "unknown.dat").write_bytes(bytes(range(256)) * 8 + b"FLAG{unknown-binary}" + bytes(range(256)))
    return root


def test_every_file_has_a_row_and_kinds_come_from_content(folder: Path, tmp_path: Path) -> None:
    out = tmp_path / "out"
    report = hunt_case(folder, out_dir=out)
    rows = _rows(report)
    on_disk = sorted(p.relative_to(folder).as_posix() for p in folder.rglob("*") if p.is_file())
    assert sorted(rows) == on_disk
    assert report["schema_version"] == CASE_SCHEMA == 2
    assert report["seen_count"] == len(on_disk) == 11

    assert rows["holiday.txt"]["kind"] == "png" and rows["holiday.txt"]["flags"] == ["FLAG{misnamed-png}"]
    assert rows["blob"]["kind"] == "jpeg" and rows["blob"]["flags"] == ["FLAG{no-extension}"]
    assert rows["song.mp3"]["kind"] == "wav" and rows["song.mp3"]["flags"] == ["FLAG{wav-named-mp3}"]
    assert rows["unknown.dat"]["status"] == "flags"
    assert rows["clean.jpg"]["status"] == "empty"

    assert rows["notes.txt"]["status"] == "skipped" and "plain text" in rows["notes.txt"]["reason"]
    assert rows["empty.png"]["status"] == "skipped" and rows["empty.png"]["reason"] == "empty file"
    assert rows[".hidden.png"]["status"] == "skipped" and rows[".hidden.png"]["reason"] == "hidden file"
    assert "FLAG{plain-text-file}" not in report["flags"]

    assert report["skipped_count"] == 3
    assert report["failed_count"] == 0
    assert report["file_count"] == 8
    assert report["file_count"] + report["skipped_count"] + report["failed_count"] == report["seen_count"]
    assert set(report["flags"]) == {
        "FLAG{misnamed-png}", "FLAG{no-extension}", "FLAG{wav-named-mp3}",
        "FLAG{same-stem-a}", "FLAG{same-stem-b}", "FLAG{unknown-binary}",
    }
    assert report["status"] == "flags"
    assert len([n for n in report["notes"] if n.startswith("skip ")]) == 3
    check_schema(report, load_schema("case.v2.json"))


def test_duplicates_are_hunted_once_and_stems_do_not_collide(folder: Path, tmp_path: Path) -> None:
    out = tmp_path / "out"
    report = hunt_case(folder, out_dir=out)
    rows = _rows(report)
    dup = rows["copy-of-photo.png"]
    assert dup["duplicate_of"] == "a/photo.png"
    assert dup["flags"] == ["FLAG{same-stem-a}"] and dup["status"] == "flags"
    assert dup["sha256"] == rows["a/photo.png"]["sha256"]
    assert "out" not in dup
    assert report["duplicate_count"] == 1

    a, b = rows["a/photo.png"], rows["b/photo.png"]
    assert a["out"] != b["out"]
    assert a["out"].startswith("photo-") and a["out"].endswith(a["sha256"][:8])
    for row in (a, b):
        doc = json.loads((out / row["out"] / "findings.json").read_text(encoding="utf-8"))
        assert doc["flags"] == row["flags"]
    folders = [p.name for p in out.iterdir() if p.is_dir()]
    assert len(folders) == len(set(folders)) == 7


def test_case_files_on_disk(folder: Path, tmp_path: Path) -> None:
    out = tmp_path / "out"
    report = hunt_case(folder, out_dir=out)
    on_disk = json.loads((out / "case.json").read_text(encoding="utf-8"))
    assert on_disk == report
    lines = [json.loads(line) for line in (out / "case.jsonl").read_text(encoding="utf-8").splitlines()]
    assert sorted(row["rel"] for row in lines) == sorted(_rows(report))
    assert {row["rel"]: row for row in lines} == _rows(report)
    text = (out / "case.txt").read_text(encoding="utf-8")
    assert "[skipped] notes.txt" in text and "[flags] blob" in text


def test_output_folder_inside_the_case_is_not_hunted(folder: Path) -> None:
    out = folder / "out"
    first = hunt_case(folder, out_dir=out)
    second = hunt_case(folder, out_dir=out)
    assert second["seen_count"] == first["seen_count"] == 11
    assert not any(rel.startswith("out/") for rel in _rows(second))


def test_include_text_hunts_plain_text(folder: Path) -> None:
    report = hunt_case(folder, include_text=True)
    rows = _rows(report)
    assert rows["notes.txt"]["status"] == "flags"
    assert "FLAG{plain-text-file}" in report["flags"]
    assert report["skipped_count"] == 2


def test_a_file_that_raises_gets_a_failed_row(folder: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    import veilscan.hunt.pipeline as pipeline

    real = pipeline.hunt_path

    def flaky(path, **kw):
        if Path(path).name == "blob":
            raise RuntimeError("decoder fell over")
        return real(path, **kw)

    monkeypatch.setattr(pipeline, "hunt_path", flaky)
    report = hunt_case(folder)
    rows = _rows(report)
    assert rows["blob"]["status"] == "failed"
    assert rows["blob"]["error"].startswith("RuntimeError: decoder fell over")
    assert rows["blob"]["complete"] is False
    assert report["failed_count"] == 1 and report["complete"] is False
    assert "FLAG{misnamed-png}" in report["flags"]
    assert any(n.startswith("failed blob") for n in report["notes"])
    assert report["file_count"] + report["skipped_count"] + report["failed_count"] == report["seen_count"]
    check_schema(report, load_schema("case.v2.json"))


def test_file_cap_is_a_named_skip(folder: Path) -> None:
    report = hunt_case(folder, max_files=2)
    assert report["file_count"] == 2
    capped = [r for r in report["files"] if "file cap 2 reached" in r.get("reason", "")]
    assert len(capped) == 6
    assert report["complete"] is False
    assert report["seen_count"] == 11


def test_size_cap_is_a_named_skip(folder: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    real = case_mod.load_hunt_config

    def small():
        cfg = real()
        cfg["case"]["max_file_bytes"] = 2000
        return cfg

    monkeypatch.setattr(case_mod, "load_hunt_config", small)
    report = hunt_case(folder)
    big = [r for r in report["files"] if "over the case cap" in r.get("reason", "")]
    assert big and all(r["status"] == "skipped" and r["size"] > 2000 for r in big)


def test_workers_give_the_same_rows(folder: Path, tmp_path: Path) -> None:
    one = hunt_case(folder, out_dir=tmp_path / "one")
    two = hunt_case(folder, out_dir=tmp_path / "two", workers=2)
    assert two["workers"] == 2

    def stable(report: dict) -> dict:
        return {
            rel: {k: v for k, v in row.items() if k not in ("elapsed_ms", "path")}
            for rel, row in _rows(report).items()
        }

    assert stable(one) == stable(two)
    assert one["flags"] == two["flags"]


def test_budget_reaches_each_file(folder: Path) -> None:
    from veilscan.hunt.budget import HuntBudget

    report = hunt_case(folder, budget=HuntBudget.load(wall_ms=1))
    assert report["budget"]["wall_ms"] == 1
    assert report["complete"] is False
    assert any("budget cap" in note for note in report["notes"])


def test_text_sniff() -> None:
    assert case_mod._looks_like_text(b"plain words\nline two\n")
    assert case_mod._looks_like_text("caf\u00e9 au lait\n".encode("utf-8"))
    assert case_mod._looks_like_text("wide text in a BOM-marked file".encode("utf-16"))
    assert not case_mod._looks_like_text(b"")
    assert not case_mod._looks_like_text(b"abc\x00def")
    assert not case_mod._looks_like_text(bytes(range(256)))


def test_case_cli_v2(folder: Path, tmp_path: Path) -> None:
    runner = CliRunner()
    out = tmp_path / "out"
    r = runner.invoke(app, ["case", str(folder), "--json", "--out", str(out), "--workers", "2"])
    assert r.exit_code == 0, r.stdout
    doc = json.loads(r.stdout)
    assert doc["schema_version"] == 2 and doc["seen_count"] == 11
    check_schema(doc, load_schema("case.v2.json"))
    r = runner.invoke(app, ["case", str(folder), "--include-text", "--max-files", "3"])
    assert r.exit_code == 0, r.stdout
    assert "skipped=" in r.stdout and "[skipped]" in r.stdout
    shutil.rmtree(out)
