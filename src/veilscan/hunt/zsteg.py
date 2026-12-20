"""zsteg-class LSB walks. Native numpy. No Ruby."""

from __future__ import annotations

from typing import Iterator

import numpy as np

from veilscan.hunt.payloads import SAMPLE_BYTES, inspect_payload
from veilscan.hunt.types import HuntFinding

_CHANS = ("r", "g", "b", "a", "rgb", "bgr", "rgba")
_ORDERS = ("row", "col", "snake", "diag")
# Walks tried only along the main diagonal: one channel per pixel, cycling R, G, B.
_DIAG_ONLY = ("cyc",)
_WALK_CHANNELS = {
    "r": (0,),
    "g": (1,),
    "b": (2,),
    "a": (3,),
    "rgb": (0, 1, 2),
    "bgr": (2, 1, 0),
    "rgba": (0, 1, 2, 3),
}

# inspect_payload reads only the first SAMPLE_BYTES of a stream, so a walk
# never needs more than this many bits.
_NEED_BITS = SAMPLE_BYTES * 8


def _order_bits(plane: np.ndarray, order: str) -> np.ndarray:
    """plane is HxW uint8 bits {0,1}. Full stream in the given pixel order."""
    if order == "col":
        return np.ascontiguousarray(plane.T).ravel()
    if order == "snake":
        out = plane.copy()
        out[1::2] = out[1::2, ::-1]
        return out.ravel()
    return plane.ravel()


def ordered_prefix(arr: np.ndarray, order: str, n_pixels: int) -> np.ndarray:
    """First n_pixels of arr (HxW or HxWxC) in row, column, or snake order.

    Returns (n, C) or (n,) values. Only the rows or columns that hold the
    prefix are touched, so the cost does not grow with the image.
    """
    h, w = arr.shape[:2]
    n = max(0, min(int(n_pixels), h * w))
    tail = arr.shape[2:]
    if n == 0 or h == 0 or w == 0:
        return arr.reshape((0, *tail))
    if order == "diag":
        idx = np.arange(min(h, w, n))
        return np.ascontiguousarray(arr[idx, idx])
    if order == "col":
        cols = min(w, -(-n // h))
        sub = arr[:, :cols]
        sub = sub.transpose(1, 0, 2) if arr.ndim == 3 else sub.T
        return np.ascontiguousarray(sub).reshape((-1, *tail))[:n]
    rows = min(h, -(-n // w))
    sub = arr[:rows]
    if order == "snake":
        sub = sub.copy()
        sub[1::2] = sub[1::2, ::-1]
    return np.ascontiguousarray(sub).reshape((-1, *tail))[:n]


def pack_prefix(bits: np.ndarray, msb_first: bool) -> bytes:
    """Pack 0/1 values into bytes. A ragged tail shorter than 8 bits is dropped."""
    flat = np.asarray(bits, dtype=np.uint8).ravel()
    n = (flat.size // 8) * 8
    if n == 0:
        return b""
    return np.packbits(flat[:n], bitorder="big" if msb_first else "little").tobytes()


def _walk_bits(rgba: np.ndarray, walk: str, bit: int, order: str) -> np.ndarray | None:
    """Full bit stream of one walk. Kept for callers that want every bit."""
    chans = _WALK_CHANNELS.get(walk)
    if chans is None or max(chans) >= rgba.shape[2]:
        return None
    h, w = rgba.shape[:2]
    values = ordered_prefix(rgba[:, :, list(chans)], order, h * w)
    return ((values >> bit) & 1).astype(np.uint8).ravel()


def iter_zsteg_findings(
    rgba: np.ndarray,
    cre,
    *,
    deep: bool = False,
    stop_on_flag: bool = False,
) -> Iterator[HuntFinding]:
    if rgba is None or rgba.ndim != 3 or rgba.shape[2] < 3:
        return
    bits = range(0, 8) if deep else range(0, 4)
    has_a = rgba.shape[2] >= 4
    seen_text: set[str] = set()
    n_out = 0
    prefix: dict[tuple[str, str], np.ndarray] = {}
    for walk in _CHANS + _DIAG_ONLY:
        if walk in {"a", "rgba"} and not has_a:
            continue
        chans = _WALK_CHANNELS.get(walk, (0,))
        need_pixels = -(-_NEED_BITS // len(chans))
        for bit in bits:
            for order in _ORDERS if walk not in _DIAG_ONLY else ("diag",):
                key = (walk, order)
                values = prefix.get(key)
                if values is None:
                    if walk == "cyc":
                        idx = np.arange(min(rgba.shape[0], rgba.shape[1], need_pixels))
                        values = np.ascontiguousarray(rgba[idx, idx, idx % 3])
                    else:
                        values = ordered_prefix(rgba[:, :, list(chans)], order, need_pixels)
                    prefix[key] = values
                stream = ((values >> bit) & 1).astype(np.uint8).ravel()
                if stream.size < 16:
                    continue
                for msb_first in (True, False):
                    raw = pack_prefix(stream, msb_first)
                    if not raw:
                        continue
                    layout = f"{walk}-b{bit}-{'msb' if msb_first else 'lsb'}-{order}"
                    for hit in inspect_payload(raw, cre):
                        text = str(hit.get("text") or "")
                        flags = list(hit.get("flags") or [])
                        dedupe = text[:200] + layout
                        if dedupe in seen_text:
                            continue
                        seen_text.add(dedupe)
                        n_out += 1
                        yield HuntFinding(
                            family="zsteg",
                            method=layout,
                            confidence=float(hit.get("confidence") or 0.8),
                            evidence=str(hit.get("kind") or "bitstream"),
                            text=text or None,
                            flag_hit=bool(flags),
                            extra={"flags": flags, "kind": hit.get("kind"), "name": hit.get("name")},
                        )
                        if stop_on_flag and flags:
                            return
                        if n_out >= 48:
                            return
