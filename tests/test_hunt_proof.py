"""v3 acceptance checks that run in CI: gym size, the negative set, the mutation run, and latency.

The latency limits here are loose on purpose: a shared CI machine is not the
reference machine. `scripts/bench_hunt.py` measures the real bars and writes
them to docs/bench/hunt_latest.md.
"""

from __future__ import annotations

import time
from pathlib import Path

import pytest
from typer.testing import CliRunner

from hunt_helpers import cover, png_bytes
from veilscan.cli import app
from veilscan.decode import decode_bytes
from veilscan.hunt.gym import run_gym, write_gym
from veilscan.hunt.mutation import mutate, run_mutations
from veilscan.hunt.negatives import run_negatives
from veilscan.hunt.pipeline import hunt_bytes


@pytest.fixture(scope="module")
def gym(tmp_path_factory: pytest.TempPathFactory) -> dict:
    return run_gym(tmp_path_factory.mktemp("gym"))


def test_gym_has_seventy_required_rows_at_tpr_one(gym: dict) -> None:
    assert gym["n"] >= 70
    assert gym["hits"] == gym["n"]
    assert gym["tpr"] == 1.0
    assert gym["required_miss"] == []


def test_gym_rows_are_complete_and_no_pass_fails(gym: dict) -> None:
    ran = [c for c in gym["cases"] if not c.get("skipped")]
    assert all(c["complete"] for c in ran), [c["name"] for c in ran if not c["complete"]]
    assert not any(c["pass_errors"] for c in ran)


def test_gym_rows_that_need_a_tool_are_not_required(gym: dict) -> None:
    for case in gym["cases"]:
        if case.get("skipped"):
            assert not case["required"], case["name"]


def test_v3_plants_do_not_hold_the_flag_in_clear(tmp_path: Path) -> None:
    cases = write_gym(tmp_path)
    names = {c.name for c in cases}
    for wanted in ("enc-base64", "zip-in-zip", "depth3-chain", "png-ihdr-height", "png-ihdr-crc-stale", "gif-frame2-qr", "jpeg-exif-thumbnail"):
        assert wanted in names, wanted
    for case in cases:
        if case.name.startswith(("enc-", "zip-in", "trailing-gzip", "tar-", "xz-", "bzip2-", "depth3", "png-ihdr", "png-after", "png-exif", "jpeg-exif", "tiff-x", "webp-exif", "gif-frame", "apng-frame", "tiff-page")):
            assert case.flag.encode("ascii") not in case.path.read_bytes(), case.name


@pytest.fixture(scope="module")
def negatives(tmp_path_factory: pytest.TempPathFactory) -> dict:
    return run_negatives(tmp_path_factory.mktemp("neg"), 16)


def test_negative_set_has_no_flag_and_hit_rate_under_two_percent(negatives: dict) -> None:
    assert negatives["n"] >= 200
    assert len(negatives["by_kind"]) >= 14
    assert negatives["flag_fp"] == 0, negatives["false_positives"]
    assert negatives["hit_fpr"] <= 0.02, negatives["false_positives"]


def test_negative_set_is_complete_and_no_pass_fails(negatives: dict) -> None:
    assert all(c["complete"] for c in negatives["cases"]), [c["name"] for c in negatives["cases"] if not c["complete"]]
    assert not any(c["pass_errors"] for c in negatives["cases"])


def test_clean_jpegs_report_empty(negatives: dict) -> None:
    jpegs = [c for c in negatives["cases"] if c["kind"] == "jpeg"]
    assert len(jpegs) >= 16
    assert all(c["status"] == "empty" for c in jpegs)


def test_negatives_cli(tmp_path: Path) -> None:
    r = CliRunner().invoke(app, ["gym", "--negatives", "--n-per-kind", "2", "--out", str(tmp_path)])
    assert r.exit_code == 0, r.stdout
    assert "flag_fp=0" in r.stdout


def test_mutation_run_has_no_unhandled_exception(tmp_path: Path, capfd: pytest.CaptureFixture[str]) -> None:
    write_gym(tmp_path)
    report = run_mutations(tmp_path, 250, seed=77)
    capfd.readouterr()
    assert report["n"] == 250
    assert report["unhandled"] == 0, report["unhandled_cases"]
    assert report["pass_errors"] == 0, report["pass_error_cases"]
    assert report["over_budget"] == 0
    assert len(report["by_op"]) >= 8


def test_mutate_is_seeded() -> None:
    import numpy as np

    data = png_bytes(cover(61))
    a = [mutate(data, np.random.default_rng(5))[1] for _ in range(3)]
    b = [mutate(data, np.random.default_rng(5))[1] for _ in range(3)]
    assert a == b
    assert mutate(b"", np.random.default_rng(1)) == ("empty", b"")


def test_hunt_and_decode_stay_fast_on_ordinary_files() -> None:
    data = png_bytes(cover(62, 1024, "sine"))
    t0 = time.perf_counter()
    result = hunt_bytes(data)
    hunt_s = time.perf_counter() - t0
    assert result.status() == "empty" and result.complete
    assert hunt_s < 12.0, hunt_s

    small = png_bytes(cover(63, 128))
    t0 = time.perf_counter()
    found = decode_bytes(small)
    decode_s = time.perf_counter() - t0
    assert not found.found
    assert decode_s < 4.0, decode_s


def test_random_bytes_have_no_carve_hit() -> None:
    import numpy as np

    data = np.random.default_rng(64).integers(0, 256, size=4 * 1024 * 1024, dtype=np.uint8).tobytes()
    result = hunt_bytes(data)
    assert [f for f in result.hits() if f.family == "carve"] == []
    assert result.flags == []
