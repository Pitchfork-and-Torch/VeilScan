"""Hunt pass registry. A pass reads one carrier feature and reports through the context.

Passes run in `order`. The order of the v2 pipeline is kept: container text,
carve, strings, raw flag harvest, the per-kind extractors, then pixels.
"""

from __future__ import annotations

from dataclasses import dataclass
from typing import Callable

from veilscan.hunt.context import HuntContext

ANY = frozenset({"*"})


@dataclass(frozen=True)
class HuntPass:
    name: str
    kinds: frozenset[str]
    order: int
    run: Callable[[HuntContext], None]
    pixel: bool = False  # reads decoded pixels only, so it can run on a frame

    def wants(self, kind: str) -> bool:
        return "*" in self.kinds or kind in self.kinds


_REGISTRY: list[HuntPass] = []


def hunt_pass(
    name: str,
    kinds: frozenset[str] | set[str],
    order: int,
    *,
    pixel: bool = False,
) -> Callable[[Callable[[HuntContext], None]], Callable[[HuntContext], None]]:
    def wrap(fn: Callable[[HuntContext], None]) -> Callable[[HuntContext], None]:
        if any(p.name == name for p in _REGISTRY):
            raise ValueError(f"duplicate hunt pass {name}")
        _REGISTRY.append(HuntPass(name, frozenset(kinds), order, fn, pixel))
        _REGISTRY.sort(key=lambda p: (p.order, p.name))
        return fn

    return wrap


def registered() -> list[HuntPass]:
    _load()
    return list(_REGISTRY)


def passes_for(kind: str) -> list[HuntPass]:
    return [p for p in registered() if p.wants(kind)]


_LOADED = False


def _load() -> None:
    global _LOADED
    if _LOADED:
        return
    _LOADED = True
    from veilscan.hunt.passes import core, extract, pixels, structure  # noqa: F401
