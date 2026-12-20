"""Regression guard: every flag and flag-bearing finding that v2.9.1 produced on the gym still appears.

The golden file was recorded from the untouched v2.9.1 pipeline. Findings
that carry no flag may move (tiers, validated carve), so they are not pinned.
"""

import json
from pathlib import Path

from veilscan.hunt.gym import write_gym
from veilscan.hunt.pipeline import hunt_path

GOLDEN = Path(__file__).parent / "golden" / "gym_v2_9_1.json"


def test_gym_matches_v2_9_1_golden(tmp_path: Path) -> None:
    golden = json.loads(GOLDEN.read_text(encoding="utf-8"))
    cases = {case.name: case for case in write_gym(tmp_path)}
    checked = 0
    for row in golden["rows"]:
        case = cases[row["name"]]
        if case.skipped:
            continue
        result = hunt_path(case.path, wordlist=case.wordlist)
        assert result.kind == row["kind"], row["name"]
        assert result.flags == row["flags"], row["name"]
        want = {(family, method) for family, method, hit in row["findings"] if hit}
        got = {(f.family, f.method) for f in result.findings if f.flag_hit}
        assert want <= got, (row["name"], sorted(want - got))
        checked += 1
    assert checked >= 38
