"""Spatial location map for embedded text, LSB anomalies, and watermark energy."""

from __future__ import annotations

from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Iterable

import numpy as np
from PIL import Image, ImageDraw

from veilscan.decode.hotspots import Hotspot, lsb_autocorr
from veilscan.image_io import save_rgb
from veilscan.viz import overlay

GRID = 16
LOCATION_SCHEMA = 1
KIND_COLORS = {
    "lsb": (48, 214, 224),
    "text": (206, 255, 74),
    "watermark": (255, 72, 96),
    "r": (255, 96, 96),
    "g": (80, 220, 110),
    "b": (56, 168, 236),
}


@dataclass
class MapRegion:
    x: int
    y: int
    w: int
    h: int
    score: float
    kind: str
    channel: str | None = None

    def to_json(self) -> dict[str, Any]:
        d: dict[str, Any] = {
            "x": int(self.x),
            "y": int(self.y),
            "w": int(self.w),
            "h": int(self.h),
            "score": round(float(self.score), 4),
            "kind": self.kind,
        }
        if self.channel:
            d["channel"] = self.channel
        return d


@dataclass
class LocationMap:
    grid: list[list[float]]
    grid_h: int
    grid_w: int
    image_h: int
    image_w: int
    regions: list[MapRegion] = field(default_factory=list)
    channels: dict[str, float] = field(default_factory=dict)

    def to_json(self) -> dict[str, Any]:
        return {
            "schema_version": LOCATION_SCHEMA,
            "grid": self.grid,
            "grid_shape": [int(self.grid_h), int(self.grid_w)],
            "image_shape": [int(self.image_h), int(self.image_w)],
            "regions": [r.to_json() for r in self.regions[:16]],
            "channels": {k: round(float(v), 4) for k, v in self.channels.items()},
        }


def build_location_map(
    rgb: np.ndarray | None,
    *,
    heatmap: np.ndarray | None = None,
    hotspots: Iterable[Hotspot] | None = None,
    regions: Iterable[tuple[int, int, int, int, str, float]] | None = None,
    detectors: Iterable[Any] | None = None,
    source_bytes: bytes | None = None,
    text_found: bool = False,
) -> LocationMap:
    if rgb is None:
        return LocationMap(grid=[[0.0]], grid_h=1, grid_w=1, image_h=0, image_w=0)
    img = np.asarray(rgb)
    if img.ndim == 2:
        img = np.stack([img, img, img], axis=-1)
    h, w = int(img.shape[0]), int(img.shape[1])
    gh = gw = GRID
    layers: dict[str, np.ndarray] = {}
    channels: dict[str, float] = {}
    for name, idx in (("r", 0), ("g", 1), ("b", 2)):
        plane = img[..., idx].astype(np.uint8) & 1
        tile = _tile_lsb_scores(plane, gh, gw)
        layers[name] = tile
        channels[name] = float(np.clip(1.0 - lsb_autocorr(plane), 0.0, 1.0))
    lsb_grid = np.maximum(np.maximum(layers["r"], layers["g"]), layers["b"])
    layers["lsb"] = lsb_grid
    channels["lsb"] = float(np.mean([channels["r"], channels["g"], channels["b"]]))
    if heatmap is not None:
        hm = _resize_grid(np.asarray(heatmap, dtype=np.float64), h, w)
        layers["watermark"] = _block_mean(hm, gh, gw)
        channels["watermark"] = float(np.clip(np.mean(hm), 0.0, 1.0))
    else:
        wm = _detector_heatmap(detectors, h, w)
        if wm is not None:
            layers["watermark"] = _block_mean(wm, gh, gw)
            channels["watermark"] = float(np.clip(np.mean(wm), 0.0, 1.0))
        else:
            channels["watermark"] = 0.0
    text_mask = np.zeros((h, w), dtype=np.float64)
    extra: list[MapRegion] = []
    if hotspots:
        for hs in list(hotspots)[:12]:
            extra.append(MapRegion(hs.x, hs.y, hs.w, hs.h, float(hs.score), "lsb", "lsb"))
            text_mask[hs.y : hs.y + hs.h, hs.x : hs.x + hs.w] = np.maximum(
                text_mask[hs.y : hs.y + hs.h, hs.x : hs.x + hs.w],
                float(hs.score),
            )
    if regions:
        for x, y, rw, rh, kind, score in regions:
            extra.append(MapRegion(int(x), int(y), int(rw), int(rh), float(score), kind))
            sl = text_mask[y : y + rh, x : x + rw]
            if sl.size:
                text_mask[y : y + rh, x : x + rw] = np.maximum(sl, float(score))
    if text_found or extra:
        channels["text"] = float(np.clip(text_mask.max() if text_mask.size else 1.0, 0.0, 1.0)) or 1.0
    else:
        channels["text"] = 0.0
    if source_bytes and b"VS31HIDE" in source_bytes:
        channels["text"] = max(channels["text"], 1.0)
    if text_mask.max() > 0:
        layers["text"] = _block_mean(text_mask, gh, gw)
    acc = np.zeros((gh, gw), dtype=np.float64)
    n = 0
    for grid in layers.values():
        acc += grid
        n += 1
    if n:
        acc /= n
    mx = float(acc.max())
    if mx > 0:
        acc = acc / mx
    acc = np.clip(acc, 0.0, 1.0)
    blobs = _regions_from_grid(acc, h, w)
    merged = _merge_regions([*extra, *blobs])
    grid = [[round(float(acc[y, x]), 4) for x in range(gw)] for y in range(gh)]
    return LocationMap(
        grid=grid,
        grid_h=gh,
        grid_w=gw,
        image_h=h,
        image_w=w,
        regions=merged,
        channels=channels,
    )


def merge_location_maps(a: LocationMap | dict | None, b: LocationMap | dict | None) -> LocationMap | None:
    left = _as_map(a)
    right = _as_map(b)
    if left is None:
        return right
    if right is None:
        return left
    gh = min(left.grid_h, right.grid_h)
    gw = min(left.grid_w, right.grid_w)
    ga = np.asarray(left.grid, dtype=np.float64)[:gh, :gw]
    gb = np.asarray(right.grid, dtype=np.float64)[:gh, :gw]
    acc = np.maximum(ga, gb)
    grid = [[round(float(acc[y, x]), 4) for x in range(gw)] for y in range(gh)]
    ch = dict(left.channels)
    for k, v in right.channels.items():
        ch[k] = max(float(ch.get(k, 0.0)), float(v))
    h = max(left.image_h, right.image_h)
    w = max(left.image_w, right.image_w)
    regions = _merge_regions([*left.regions, *right.regions])
    return LocationMap(grid=grid, grid_h=gh, grid_w=gw, image_h=h, image_w=w, regions=regions, channels=ch)


def render_location_overlay(rgb: np.ndarray, loc: LocationMap | dict, alpha: float = 0.45) -> np.ndarray:
    img = np.asarray(rgb)
    if img.ndim == 2:
        img = np.stack([img, img, img], axis=-1)
    img = np.ascontiguousarray(img[..., :3], dtype=np.uint8)
    h, w = img.shape[:2]
    data = loc.to_json() if isinstance(loc, LocationMap) else loc
    grid = np.asarray(data.get("grid") or [[0.0]], dtype=np.float64)
    hm = _resize_grid(grid, h, w)
    vis = overlay(img, hm, alpha=alpha)
    photo = Image.fromarray(vis)
    draw = ImageDraw.Draw(photo)
    for row in data.get("regions") or []:
        kind = str(row.get("kind") or "lsb")
        color = KIND_COLORS.get(kind, KIND_COLORS["lsb"])
        x0 = int(row["x"])
        y0 = int(row["y"])
        x1 = x0 + max(1, int(row["w"]))
        y1 = y0 + max(1, int(row["h"]))
        draw.rectangle((x0, y0, x1, y1), outline=color, width=2)
    return np.asarray(photo, dtype=np.uint8)


def render_location_chart(loc: LocationMap | dict, width: int = 640, height: int = 360) -> np.ndarray:
    data = loc.to_json() if isinstance(loc, LocationMap) else loc
    canvas = Image.new("RGB", (width, height), (12, 16, 22))
    draw = ImageDraw.Draw(canvas)
    grid = np.asarray(data.get("grid") or [[0.0]], dtype=np.float64)
    gh, gw = grid.shape
    pad = 16
    cell_w = max(4, (width // 2 - pad * 2) // max(gw, 1))
    cell_h = max(4, (height - pad * 2) // max(gh, 1))
    for y in range(gh):
        for x in range(gw):
            v = float(grid[y, x])
            color = (int(20 + 235 * v), int(40 + 80 * v), int(255 * (1.0 - v)))
            x0 = pad + x * cell_w
            y0 = pad + y * cell_h
            draw.rectangle((x0, y0, x0 + cell_w - 1, y0 + cell_h - 1), fill=color)
    bar_x = width // 2 + pad
    bar_w = width - bar_x - pad
    channels = data.get("channels") or {}
    names = list(channels.keys()) or ["lsb"]
    row_h = max(18, (height - pad * 2) // max(len(names), 1))
    for i, name in enumerate(names):
        val = float(channels.get(name) or 0.0)
        y0 = pad + i * row_h
        bw = max(1, int(bar_w * min(max(val, 0.0), 1.0)))
        color = KIND_COLORS.get(name, (200, 200, 210))
        draw.rectangle((bar_x, y0, bar_x + bw, y0 + row_h - 6), fill=color)
        draw.text((bar_x, y0), f"{name} {val:.2f}", fill=(232, 236, 242))
    return np.asarray(canvas, dtype=np.uint8)


def save_location_overlay(
    path: str | Path,
    rgb: np.ndarray,
    loc: LocationMap | dict,
) -> Path:
    dest = Path(path)
    save_rgb(dest, render_location_overlay(rgb, loc))
    return dest


def save_location_chart(path: str | Path, loc: LocationMap | dict) -> Path:
    dest = Path(path)
    save_rgb(dest, render_location_chart(loc))
    return dest


def _tile_lsb_scores(plane: np.ndarray, gh: int, gw: int) -> np.ndarray:
    h, w = plane.shape
    out = np.zeros((gh, gw), dtype=np.float64)
    for gy in range(gh):
        y0 = int(gy * h / gh)
        y1 = int((gy + 1) * h / gh)
        if y1 <= y0:
            y1 = min(h, y0 + 1)
        for gx in range(gw):
            x0 = int(gx * w / gw)
            x1 = int((gx + 1) * w / gw)
            if x1 <= x0:
                x1 = min(w, x0 + 1)
            tile = plane[y0:y1, x0:x1]
            if tile.size < 16 or min(tile.shape) < 4:
                out[gy, gx] = float(tile.mean()) if tile.size else 0.0
                continue
            corr = lsb_autocorr(tile) if min(tile.shape) >= 8 else 1.0
            mix = 0.6 * (1.0 - corr) + 0.4 * float(tile.var() * 4.0)
            out[gy, gx] = float(np.clip(mix, 0.0, 1.0))
    return out


def _block_mean(arr: np.ndarray, gh: int, gw: int) -> np.ndarray:
    h, w = arr.shape[:2]
    out = np.zeros((gh, gw), dtype=np.float64)
    for gy in range(gh):
        y0 = int(gy * h / gh)
        y1 = max(y0 + 1, int((gy + 1) * h / gh))
        for gx in range(gw):
            x0 = int(gx * w / gw)
            x1 = max(x0 + 1, int((gx + 1) * w / gw))
            out[gy, gx] = float(np.mean(arr[y0:y1, x0:x1]))
    mx = float(out.max())
    if mx > 0:
        out = out / mx
    return out


def _resize_grid(arr: np.ndarray, h: int, w: int) -> np.ndarray:
    src = np.asarray(arr, dtype=np.float64)
    if src.ndim != 2:
        src = src.reshape(src.shape[0], -1)
    if src.shape == (h, w):
        return src
    try:
        import cv2

        return cv2.resize(src.astype(np.float32), (w, h), interpolation=cv2.INTER_LINEAR).astype(np.float64)
    except Exception:
        ys = (np.linspace(0, src.shape[0] - 1, h)).astype(int)
        xs = (np.linspace(0, src.shape[1] - 1, w)).astype(int)
        return src[ys][:, xs]


def _detector_heatmap(detectors: Iterable[Any] | None, h: int, w: int) -> np.ndarray | None:
    if not detectors:
        return None
    acc = np.zeros((h, w), dtype=np.float64)
    n = 0
    for d in detectors:
        hm = getattr(d, "heatmap", None)
        if hm is None:
            continue
        acc += _resize_grid(np.asarray(hm, dtype=np.float64), h, w)
        n += 1
    if n == 0:
        return None
    acc /= n
    mx = float(acc.max())
    if mx > 0:
        acc = acc / mx
    return acc


def _regions_from_grid(grid: np.ndarray, h: int, w: int) -> list[MapRegion]:
    mx = float(grid.max())
    if mx <= 0:
        return []
    thresh = max(0.55, 0.65 * mx)
    binary = grid >= thresh
    if not np.any(binary):
        return []
    try:
        from scipy import ndimage

        labeled, n = ndimage.label(binary)
    except Exception:
        ys, xs = np.where(binary)
        if ys.size == 0:
            return []
        return [_grid_box(int(xs.min()), int(ys.min()), int(xs.max()), int(ys.max()), grid, h, w, "lsb")]
    out: list[MapRegion] = []
    gh, gw = grid.shape
    for i in range(1, int(n) + 1):
        ys, xs = np.where(labeled == i)
        if ys.size == 0:
            continue
        out.append(_grid_box(int(xs.min()), int(ys.min()), int(xs.max()), int(ys.max()), grid, h, w, "lsb"))
        if len(out) >= 8:
            break
    return out


def _grid_box(x0: int, y0: int, x1: int, y1: int, grid: np.ndarray, h: int, w: int, kind: str) -> MapRegion:
    gh, gw = grid.shape
    px0 = int(x0 * w / gw)
    py0 = int(y0 * h / gh)
    px1 = int((x1 + 1) * w / gw)
    py1 = int((y1 + 1) * h / gh)
    score = float(grid[y0 : y1 + 1, x0 : x1 + 1].mean())
    return MapRegion(px0, py0, max(1, px1 - px0), max(1, py1 - py0), score, kind)


def _merge_regions(rows: list[MapRegion]) -> list[MapRegion]:
    ordered = sorted(rows, key=lambda r: -r.score)
    kept: list[MapRegion] = []
    for row in ordered:
        if any(_iou(row, k) > 0.55 for k in kept):
            continue
        kept.append(row)
        if len(kept) >= 12:
            break
    return kept


def _iou(a: MapRegion, b: MapRegion) -> float:
    x0 = max(a.x, b.x)
    y0 = max(a.y, b.y)
    x1 = min(a.x + a.w, b.x + b.w)
    y1 = min(a.y + a.h, b.y + b.h)
    if x1 <= x0 or y1 <= y0:
        return 0.0
    inter = (x1 - x0) * (y1 - y0)
    union = a.w * a.h + b.w * b.h - inter
    return inter / union if union else 0.0


def _as_map(value: LocationMap | dict | None) -> LocationMap | None:
    if value is None:
        return None
    if isinstance(value, LocationMap):
        return value
    grid = value.get("grid") or [[0.0]]
    gh, gw = value.get("grid_shape") or [len(grid), len(grid[0]) if grid else 0]
    ih, iw = value.get("image_shape") or [0, 0]
    regions = [
        MapRegion(
            int(r["x"]),
            int(r["y"]),
            int(r["w"]),
            int(r["h"]),
            float(r.get("score") or 0.0),
            str(r.get("kind") or "lsb"),
            r.get("channel"),
        )
        for r in value.get("regions") or []
    ]
    return LocationMap(
        grid=grid,
        grid_h=int(gh),
        grid_w=int(gw),
        image_h=int(ih),
        image_w=int(iw),
        regions=regions,
        channels=dict(value.get("channels") or {}),
    )
