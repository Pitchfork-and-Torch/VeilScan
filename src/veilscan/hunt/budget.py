"""Per-file work budget for hunt. A cap that stops work always leaves a named note."""

from __future__ import annotations

import contextlib
import contextvars
import sys
import time
import zlib
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Iterator

from veilscan.inflate import inflate_capped

_NO_LIMIT = sys.maxsize

# Used only when configs/hunt.yaml is not on disk (a wheel install). A test
# asserts these equal the YAML so the file stays the single source.
_FALLBACK: dict[str, dict[str, int]] = {
    "budget": {
        "max_input_bytes": 268435456,
        "max_pixels": 64000000,
        "max_inflate_bytes": 8388608,
        "max_total_inflate": 67108864,
        "max_members": 256,
        "max_depth": 3,
        "max_children": 32,
        "max_frames": 16,
        "wall_ms": 60000,
    },
    "case": {
        "max_files": 2000,
        "max_file_bytes": 268435456,
    },
}

_LIMIT_KEYS = tuple(_FALLBACK["budget"])
_CACHE: dict[str, dict[str, Any]] = {}


def config_path() -> Path:
    return Path(__file__).resolve().parents[3] / "configs" / "hunt.yaml"


def load_hunt_config(path: str | Path | None = None) -> dict[str, dict[str, Any]]:
    """Sections of configs/hunt.yaml. Missing keys fall back to the shipped defaults."""
    target = Path(path) if path else config_path()
    key = str(target)
    if key not in _CACHE:
        loaded: dict[str, Any] = {}
        if target.is_file():
            import yaml

            loaded = yaml.safe_load(target.read_text(encoding="utf-8")) or {}
        merged: dict[str, dict[str, Any]] = {}
        for section, defaults in _FALLBACK.items():
            values = dict(defaults)
            values.update({k: v for k, v in (loaded.get(section) or {}).items() if v is not None})
            merged[section] = values
        _CACHE[key] = merged
    return {section: dict(values) for section, values in _CACHE[key].items()}


@dataclass
class HuntBudget:
    max_input_bytes: int
    max_pixels: int
    max_inflate_bytes: int
    max_total_inflate: int
    max_members: int
    max_depth: int
    max_children: int
    max_frames: int
    wall_ms: int
    started: float = field(default_factory=time.perf_counter)
    inflated: int = 0
    children: int = 0
    skipped: list[dict[str, str]] = field(default_factory=list)
    _seen: set[tuple[str, str]] = field(default_factory=set, repr=False)

    @classmethod
    def load(cls, path: str | Path | None = None, **overrides: int | None) -> "HuntBudget":
        values = load_hunt_config(path)["budget"]
        for name, value in overrides.items():
            if value is not None:
                if name not in _LIMIT_KEYS:
                    raise KeyError(f"unknown budget limit {name}")
                values[name] = int(value)
        return cls(**{name: int(values[name]) for name in _LIMIT_KEYS})

    @classmethod
    def unlimited(cls) -> "HuntBudget":
        """--no-budget. Depth stays finite so a self-nesting file still ends."""
        return cls(
            max_input_bytes=_NO_LIMIT,
            max_pixels=_NO_LIMIT,
            max_inflate_bytes=_NO_LIMIT,
            max_total_inflate=_NO_LIMIT,
            max_members=_NO_LIMIT,
            max_depth=8,
            max_children=_NO_LIMIT,
            max_frames=_NO_LIMIT,
            wall_ms=0,
        )

    def restart(self) -> "HuntBudget":
        """Fresh counters for the next file. Limits are kept."""
        self.started = time.perf_counter()
        self.inflated = 0
        self.children = 0
        self.skipped = []
        self._seen = set()
        return self

    def elapsed_ms(self) -> float:
        return (time.perf_counter() - self.started) * 1000.0

    def expired(self) -> bool:
        return self.wall_ms > 0 and self.elapsed_ms() >= self.wall_ms

    def inflate_room(self) -> int:
        return max(0, min(self.max_inflate_bytes, self.max_total_inflate - self.inflated))

    def take_inflate(self, n: int) -> bool:
        if n > self.max_inflate_bytes or self.inflated + n > self.max_total_inflate:
            return False
        self.inflated += int(n)
        return True

    def take_child(self) -> bool:
        if self.children >= self.max_children:
            return False
        self.children += 1
        return True

    def skip(self, what: str, why: str) -> None:
        """Record work that a cap stopped. One entry per (what, why)."""
        key = (what, why)
        if key in self._seen:
            return
        self._seen.add(key)
        self.skipped.append({"what": what, "why": why})

    @property
    def complete(self) -> bool:
        return not self.skipped

    def notes(self) -> list[str]:
        return [f"budget: {row['what']} skipped ({row['why']})" for row in self.skipped]

    def limits(self) -> dict[str, int | None]:
        out: dict[str, int | None] = {}
        for name in _LIMIT_KEYS:
            value = int(getattr(self, name))
            out[name] = None if value >= _NO_LIMIT else value
        if not self.wall_ms:
            out["wall_ms"] = None
        return out

    def to_json(self) -> dict[str, Any]:
        return {
            "limits": self.limits(),
            "spent": {
                "wall_ms": round(self.elapsed_ms(), 1),
                "inflate_bytes": int(self.inflated),
                "children": int(self.children),
            },
            "skipped": [dict(row) for row in self.skipped],
        }


_ACTIVE: contextvars.ContextVar[HuntBudget | None] = contextvars.ContextVar("veilscan_hunt_budget", default=None)


def current() -> HuntBudget:
    """The budget of the hunt in progress, or fresh defaults for a direct module call."""
    active = _ACTIVE.get()
    return active if active is not None else HuntBudget.load()


@contextlib.contextmanager
def use(budget: HuntBudget) -> Iterator[HuntBudget]:
    token = _ACTIVE.set(budget)
    try:
        yield budget
    finally:
        _ACTIVE.reset(token)


def bounded_inflate(
    data: bytes,
    budget: HuntBudget | None = None,
    wbits: int = zlib.MAX_WBITS,
    *,
    what: str = "compressed stream",
) -> bytes | None:
    """zlib inflate under the per-stream and per-file caps. None plus a budget note at a cap."""
    b = budget if budget is not None else current()
    room = b.inflate_room()
    if room <= 0:
        b.skip(what, f"total inflate cap {b.max_total_inflate} bytes")
        return None
    out, capped = inflate_capped(data, room, wbits)
    if capped:
        if room < b.max_inflate_bytes:
            b.skip(what, f"total inflate cap {b.max_total_inflate} bytes")
        else:
            b.skip(what, f"inflate cap {b.max_inflate_bytes} bytes per stream")
        return None
    if out is None:
        return None
    b.inflated += len(out)
    return out
