from __future__ import annotations

from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

import numpy as np

from veilscan.decode.hotspots import find_lsb_hotspots, lsb_autocorr
from veilscan.image_io import save_rgb
from veilscan.viz import overlay


@dataclass
class LocationMap:
    grid_h: int
    grid_w: int
    scores: list[list[float]]
    regions: list[dict[str, Any]] = field(default_factory=list)
    channels: dict[str, float] = field(default_factory=dict)
    image_shape: tuple[int, int] = (0, 0)

    def to_json(self) -> dict[str, Any]:
        return {
            "grid_h": int(self.grid_h),
            "grid_w": int(self.grid_w),
            "scores": self.scores,
            "regions": self.regions,
            "channels": {k: round(float(v), 6) for k, v in self.channels.items()},
            "image_shape": [int(self.image_shape[0]), int(self.image_shape[1])],
        }

    def heatmap(self) -> np.ndarray:
        h, w = self.image_shape
        grid = np.asarray(self.scores, dtype=np.float64)
        if h <= 0 or w <= 0:
            return grid
        import cv2

        return cv2.resize(grid.astype(np.float32), (w, h), interpolation=cv2.INTER_LINEAR).astype(np.float64)


def _cell_score(plane: np.ndarray) -> float:
    if plane.size == 0:
        return 0.0
    corr = lsb_autocorr(plane)
    ones = float(np.mean(plane))
    balance = 1.0 - abs(ones - 0.5) * 2.0
    return float(np.clip(0.65 * max(0.0, 1.0 - corr) + 0.35 * balance, 0.0, 1.0))


def _channel_energy(rgb: np.ndarray, index: int) -> float:
    plane = (rgb[..., index] & 1).astype(np.uint8)
    return _cell_score(plane)


def build_location_map(
    rgb: np.ndarray,
    *,
    watermark: np.ndarray | None = None,
    grid: int = 8,
    hotspots=None,
    payload_bbox: tuple[int, int, int, int] | None = None,
) -> LocationMap:
    img = np.asarray(rgb)
    if img.ndim == 2:
        img = np.stack([img, img, img], axis=-1)
    h, w = img.shape[:2]
    gh = max(1, int(grid))
    gw = max(1, int(grid))
    scores = [[0.0 for _ in range(gw)] for _ in range(gh)]
    wm = None
    if watermark is not None:
        wm = np.asarray(watermark, dtype=np.float64)
        if wm.shape != (h, w):
            import cv2

            wm = cv2.resize(wm.astype(np.float32), (w, h), interpolation=cv2.INTER_LINEAR)
        peak = float(wm.max()) if wm.size else 0.0
        if peak > 0:
            wm = wm / peak
    for gy in range(gh):
        y0 = int(round(gy * h / gh))
        y1 = int(round((gy + 1) * h / gh))
        for gx in range(gw):
            x0 = int(round(gx * w / gw))
            x1 = int(round((gx + 1) * w / gw))
            cell = img[y0:y1, x0:x1]
            if cell.size == 0:
                continue
            channel_scores = [_cell_score((cell[..., c] & 1).astype(np.uint8)) for c in range(min(3, cell.shape[2]))]
            lsb = float(np.mean(channel_scores)) if channel_scores else 0.0
            energy = float(np.mean(wm[y0:y1, x0:x1])) if wm is not None else 0.0
            scores[gy][gx] = round(float(np.clip(0.55 * lsb + 0.45 * energy, 0.0, 1.0)), 6)
    regions: list[dict[str, Any]] = []
    spots = list(hotspots) if hotspots is not None else find_lsb_hotspots(img)
    for hs in spots[:12]:
        regions.append(
            {
                "x": int(hs.x),
                "y": int(hs.y),
                "w": int(hs.w),
                "h": int(hs.h),
                "score": round(float(hs.score), 6),
                "kind": "lsb",
            }
        )
    if payload_bbox is not None:
        x, y, bw, bh = payload_bbox
        regions.append(
            {
                "x": int(x),
                "y": int(y),
                "w": int(bw),
                "h": int(bh),
                "score": 1.0,
                "kind": "payload",
            }
        )
    if wm is not None:
        thresh = 0.65
        mask = wm >= thresh
        if mask.any():
            ys, xs = np.where(mask)
            regions.append(
                {
                    "x": int(xs.min()),
                    "y": int(ys.min()),
                    "w": int(xs.max() - xs.min() + 1),
                    "h": int(ys.max() - ys.min() + 1),
                    "score": round(float(wm[mask].mean()), 6),
                    "kind": "watermark",
                }
            )
    luma = img[..., :3].astype(np.float64).mean(axis=2).astype(np.uint8) & 1
    channels = {
        "r": _channel_energy(img, 0),
        "g": _channel_energy(img, 1) if img.shape[2] > 1 else 0.0,
        "b": _channel_energy(img, 2) if img.shape[2] > 2 else 0.0,
        "luma": _cell_score(luma),
    }
    return LocationMap(
        grid_h=gh,
        grid_w=gw,
        scores=scores,
        regions=regions,
        channels=channels,
        image_shape=(h, w),
    )


def render_location_overlay(rgb: np.ndarray, loc: LocationMap, alpha: float = 0.45) -> np.ndarray:
    base = overlay(rgb, loc.heatmap(), alpha=alpha)
    from PIL import Image, ImageDraw

    canvas = Image.fromarray(base).convert("RGB")
    draw = ImageDraw.Draw(canvas)
    colors = {
        "lsb": (255, 176, 48),
        "payload": (206, 255, 74),
        "watermark": (90, 230, 255),
    }
    for region in loc.regions:
        color = colors.get(str(region.get("kind")), (255, 72, 96))
        x = int(region["x"])
        y = int(region["y"])
        w = int(region["w"])
        h = int(region["h"])
        draw.rectangle((x, y, x + max(w - 1, 1), y + max(h - 1, 1)), outline=color, width=2)
    return np.asarray(canvas, dtype=np.uint8)


def save_location_overlay(path: str | Path, rgb: np.ndarray, loc: LocationMap) -> Path:
    dest = Path(path)
    save_rgb(dest, render_location_overlay(rgb, loc))
    return dest
