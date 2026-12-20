"""Mutation run: hunt damaged copies of the gym files and count what breaks. Eval-only.

A mutated file must never raise out of `hunt_bytes` and must never run past
the wall budget by more than one pass.
"""

from __future__ import annotations

import time
import traceback
import warnings
from pathlib import Path

import numpy as np

_OPS = ("flip", "flip-head", "truncate", "zero-run", "ff-run", "duplicate", "delete", "splice", "length-field", "insert")


def mutate(data: bytes, rng: np.random.Generator, other: bytes = b"") -> tuple[str, bytes]:
    """One seeded mutation. Header-weighted, because that is where parsers live."""
    if not data:
        return "empty", data
    buf = bytearray(data)
    n = len(buf)
    op = _OPS[int(rng.integers(0, len(_OPS)))]
    if op == "flip":
        for _ in range(int(rng.integers(1, 9))):
            buf[int(rng.integers(0, n))] ^= 1 << int(rng.integers(0, 8))
    elif op == "flip-head":
        head = min(n, 512)
        for _ in range(int(rng.integers(1, 9))):
            buf[int(rng.integers(0, head))] = int(rng.integers(0, 256))
    elif op == "truncate":
        buf = buf[: int(rng.integers(0, n))]
    elif op in ("zero-run", "ff-run"):
        at = int(rng.integers(0, n))
        run = int(rng.integers(1, 65))
        buf[at : at + run] = (b"\x00" if op == "zero-run" else b"\xff") * len(buf[at : at + run])
    elif op == "duplicate":
        at = int(rng.integers(0, n))
        run = int(rng.integers(1, min(n, 4096) + 1))
        buf[at:at] = buf[at : at + run]
    elif op == "delete":
        at = int(rng.integers(0, n))
        del buf[at : at + int(rng.integers(1, 257))]
    elif op == "splice":
        donor = other or data
        at = int(rng.integers(0, n))
        start = int(rng.integers(0, len(donor)))
        buf[at:at] = donor[start : start + int(rng.integers(1, 2049))]
    elif op == "length-field":
        # Overwrite 4 bytes with an extreme big- or little-endian length.
        at = int(rng.integers(0, max(1, n - 4)))
        value = (0xFFFFFFFF, 0x7FFFFFFF, 0x80000000, 0x00FFFFFF, 0)[int(rng.integers(0, 5))]
        buf[at : at + 4] = value.to_bytes(4, "big" if rng.integers(0, 2) else "little")[: len(buf[at : at + 4])]
    else:
        at = int(rng.integers(0, n))
        buf[at:at] = rng.integers(0, 256, size=int(rng.integers(1, 257)), dtype=np.uint8).tobytes()
    return op, bytes(buf)


def run_mutations(
    seeds_dir: Path,
    n: int = 2000,
    *,
    seed: int = 3000,
    max_seed_bytes: int = 4 * 1024 * 1024,
    slack_ms: float = 5000.0,
) -> dict:
    """Hunt `n` mutated copies of the files under `seeds_dir`.

    `unhandled` counts exceptions that left `hunt_bytes`. `pass_errors` counts
    passes that failed inside the driver and were turned into a note.
    `over_budget` counts runs past the wall budget plus `slack_ms`.
    """
    from veilscan.hunt.budget import HuntBudget
    from veilscan.hunt.pipeline import hunt_bytes

    seeds = [
        (p.name, p.read_bytes())
        for p in sorted(Path(seeds_dir).iterdir())
        if p.is_file() and 0 < p.stat().st_size <= max_seed_bytes
    ]
    if not seeds:
        raise ValueError(f"no seed files in {seeds_dir}")
    rng = np.random.default_rng(seed)
    wall_ms = HuntBudget.load().wall_ms
    unhandled: list[dict] = []
    pass_errors: list[dict] = []
    over: list[dict] = []
    incomplete = 0
    slowest = {"ms": 0.0}
    by_op: dict[str, int] = {}
    t0 = time.perf_counter()
    for i in range(n):
        name, data = seeds[int(rng.integers(0, len(seeds)))]
        donor = seeds[int(rng.integers(0, len(seeds)))][1]
        op, bad = mutate(data, rng, donor)
        by_op[op] = by_op.get(op, 0) + 1
        t1 = time.perf_counter()
        try:
            with warnings.catch_warnings():
                warnings.simplefilter("ignore")
                result = hunt_bytes(bad)
        except Exception as exc:  # the thing this run exists to count
            unhandled.append(
                {"i": i, "seed": name, "op": op, "error": f"{type(exc).__name__}: {exc}"[:200], "where": traceback.format_exc().splitlines()[-3].strip()[:200]}
            )
            continue
        ms = (time.perf_counter() - t1) * 1000.0
        if ms > slowest["ms"]:
            slowest = {"ms": round(ms, 1), "i": i, "seed": name, "op": op}
        if wall_ms and ms > wall_ms + slack_ms:
            over.append({"i": i, "seed": name, "op": op, "ms": round(ms, 1)})
        incomplete += int(not result.complete)
        failed = [row for row in result.budget.get("skipped", []) if row["why"].startswith("error")]
        if failed:
            pass_errors.append({"i": i, "seed": name, "op": op, "errors": failed[:4]})
    return {
        "n": n,
        "seed": seed,
        "seed_files": len(seeds),
        "unhandled": len(unhandled),
        "pass_errors": len(pass_errors),
        "over_budget": len(over),
        "incomplete": incomplete,
        "slowest": slowest,
        "by_op": by_op,
        "wall_ms": round((time.perf_counter() - t0) * 1000.0, 1),
        "unhandled_cases": unhandled[:40],
        "pass_error_cases": pass_errors[:40],
        "over_budget_cases": over[:40],
    }
