"""Stegsolve-class bitplane sheet plus bit-plane and visible QR."""

from __future__ import annotations

from pathlib import Path
from typing import Callable

import numpy as np
from PIL import Image, ImageDraw, ImageFont

from veilscan.hunt.flags import find_flags
from veilscan.hunt.types import HuntFinding

_CH_NAMES = ("R", "G", "B", "A")

# Default-depth QR policy. Measured on a 4 vCPU runner: one detector call on
# a 12 MP noise plane costs about 2.5 s, so a sweep of every plane at native
# size cannot fit the hunt budget. The default sweep runs the detector only
# where a plane shows structure. --deep runs every plane at full size.
_TILE = 16
_EXCESS = 0.14          # neighbour agreement above an independent-pixel plane
_MIX_LO, _MIX_HI = 0.08, 0.92
_MAX_BOXES = 3          # structured regions tried per plane
_SMALL = 400            # up to this side: scales 1, 2, 4
_MEDIUM = 800           # up to this side: scales 1, 2
_LARGE = 1024           # above this side: area-downscale to this side
_AREA_CAP = 24_000_000  # detector pixels per file at default depth

_FINDER = np.array(
    [
        [1, 1, 1, 1, 1, 1, 1],
        [1, 0, 0, 0, 0, 0, 1],
        [1, 0, 1, 1, 1, 0, 1],
        [1, 0, 1, 1, 1, 0, 1],
        [1, 0, 1, 1, 1, 0, 1],
        [1, 0, 0, 0, 0, 0, 1],
        [1, 1, 1, 1, 1, 1, 1],
    ],
    dtype=np.uint8,
)


def _font() -> ImageFont.ImageFont:
    try:
        return ImageFont.load_default()
    except Exception:
        return ImageFont.load_default()


def render_bitplane_sheet(
    arr: np.ndarray,
    dest: Path,
    *,
    max_cell: int = 128,
) -> Path:
    """arr is HxW (palette) or HxWxC. Bit 7 left, bit 0 right. One row per channel."""
    dest.parent.mkdir(parents=True, exist_ok=True)
    if arr.ndim == 2:
        planes = arr[:, :, None]
        names = ("P",)
    else:
        planes = arr
        names = _CH_NAMES[: planes.shape[2]]
    h, w = planes.shape[:2]
    scale = min(1.0, max_cell / max(h, w))
    cw = max(16, int(w * scale))
    ch = max(16, int(h * scale))
    pad = 4
    label_h = 14
    cols, rows = 8, len(names)
    sheet_w = cols * (cw + pad) + pad
    sheet_h = rows * (ch + pad + label_h) + pad
    sheet = Image.new("RGB", (sheet_w, sheet_h), (16, 18, 22))
    draw = ImageDraw.Draw(sheet)
    font = _font()
    for ri, name in enumerate(names):
        # Nearest-neighbour resize picks whole pixels, so shrinking the channel
        # first and taking the bit after gives the same cell as the reverse.
        chan = np.ascontiguousarray(planes[:, :, ri])
        small = np.asarray(Image.fromarray(chan, mode="L").resize((cw, ch), Image.Resampling.NEAREST))
        for bit in range(7, -1, -1):
            ci = 7 - bit
            plane = ((small >> bit) & 1).astype(np.uint8) * 255
            im = Image.fromarray(plane, mode="L")
            x = pad + ci * (cw + pad)
            y = pad + ri * (ch + pad + label_h) + label_h
            sheet.paste(im.convert("RGB"), (x, y))
            draw.text((x, y - label_h), f"{name}{bit}", fill=(180, 190, 200), font=font)
    sheet.save(dest, "PNG")
    return dest


class _Sweep:
    """Detector state for one file: the area spent and the cap."""

    def __init__(self, deep: bool, on_cap: Callable[[], None] | None, expired: Callable[[], bool] | None) -> None:
        import cv2

        self.cv2 = cv2
        self.det = cv2.QRCodeDetector()
        self.deep = deep
        self.spent = 0
        self.capped = False
        self._on_cap = on_cap
        self._expired = expired

    def _room(self, pixels: int) -> bool:
        if self._expired is not None and self._expired():
            self.capped = True
            return False
        if self.deep:
            return True
        if self.spent + pixels > _AREA_CAP:
            if not self.capped and self._on_cap is not None:
                self._on_cap()
            self.capped = True
            return False
        return True

    def detect(self, img: np.ndarray) -> str | None:
        if not self._room(int(img.size)):
            return None
        self.spent += int(img.size)
        try:
            val, _pts, _ = self.det.detectAndDecode(img)
        except Exception:
            return None
        return val or None

    def scaled(self, img: np.ndarray, scales: tuple[int, ...]) -> list[str]:
        """Both polarities at each integer upscale. img is uint8 0/255."""
        cv2 = self.cv2
        h, w = img.shape[:2]
        out: list[str] = []
        for inv in (False, True):
            base = 255 - img if inv else img
            for sc in scales:
                im = base if sc == 1 else cv2.resize(base, (w * sc, h * sc), interpolation=cv2.INTER_NEAREST)
                val = self.detect(im)
                if val and val not in out:
                    out.append(val)
        return out


def _structured_boxes(plane: np.ndarray) -> list[tuple[int, int, int, int]]:
    """Regions of a 0/1 plane whose neighbours agree more than independent pixels would.

    LSB noise agrees with its neighbour about half the time. A drawn code
    with modules of two pixels or more agrees far more often. Flat areas are
    skipped because they hold one value only.
    """
    import cv2

    h, w = plane.shape
    th, tw = h // _TILE, w // _TILE
    if th < 2 or tw < 2:
        return [(0, 0, w, h)]
    hh, ww = th * _TILE, tw * _TILE
    core = plane[:hh, :ww]
    same_h = np.empty((hh, ww), dtype=np.uint8)
    same_h[:, :-1] = core[:, 1:] == core[:, :-1]
    same_h[:, -1] = same_h[:, -2]
    same_v = np.empty((hh, ww), dtype=np.uint8)
    same_v[:-1] = core[1:] == core[:-1]
    same_v[-1] = same_v[-2]

    def tiles(a: np.ndarray) -> np.ndarray:
        # INTER_AREA at a whole-number factor is the exact tile mean.
        return cv2.resize(a.astype(np.float32, copy=False), (tw, th), interpolation=cv2.INTER_AREA)

    agree = (tiles(same_h) + tiles(same_v)) * 0.5
    dens = tiles(core)
    baseline = dens * dens + (1.0 - dens) * (1.0 - dens)
    mask = ((agree - baseline) >= _EXCESS) & (dens >= _MIX_LO) & (dens <= _MIX_HI)
    if not mask.any():
        return []
    def to_pixels(x: int, y: int, bw: int, bh: int) -> tuple[int, int, int, int]:
        x0, y0 = max(0, (x - 1) * _TILE), max(0, (y - 1) * _TILE)
        x1 = w if x + bw >= tw else min(w, (x + bw + 1) * _TILE)
        y1 = h if y + bh >= th else min(h, (y + bh + 1) * _TILE)
        return x0, y0, x1, y1

    grown = cv2.dilate(mask.astype(np.uint8), np.ones((3, 3), np.uint8))
    n, _labels, stats, _cent = cv2.connectedComponentsWithStats(grown, connectivity=8)
    parts: list[tuple[int, tuple[int, int, int, int]]] = []
    for i in range(1, n):
        x, y, bw, bh, area = (int(v) for v in stats[i])
        if bw >= 3 and bh >= 3:
            parts.append((area, to_pixels(x, y, bw, bh)))
    if not parts:
        return []
    parts.sort(reverse=True)
    boxes = [box for _area, box in parts[:_MAX_BOXES]]
    if len(parts) > 1:
        # A code with modules wider than a tile marks only its module edges,
        # which can fall into separate regions. Their union covers the code.
        ys, xs = np.nonzero(grown)
        whole = to_pixels(int(xs.min()), int(ys.min()), int(xs.max() - xs.min()) + 1, int(ys.max() - ys.min()) + 1)
        if whole not in boxes:
            boxes.insert(0, whole)
    return boxes


def _finder_boxes(plane: np.ndarray) -> list[tuple[int, int, int, int]]:
    """Boxes around exact one-pixel-module finder patterns, either polarity.

    A code drawn at one pixel per module looks like noise to the agreement
    test. Its three 7x7 finder patterns do not occur by chance (2^-49 each).
    """
    import cv2

    h, w = plane.shape
    if h < 21 or w < 21:
        return []
    out: list[tuple[int, int, int, int]] = []
    bar = np.ones((1, 7), np.uint8)
    for dark in (1, 0):
        src = plane if dark == 1 else (1 - plane)
        # Top edge of a finder is seven dark pixels in a row. anchor=(0, 0)
        # puts the run start at the marked pixel.
        runs = cv2.erode(src, bar, anchor=(0, 0), borderType=cv2.BORDER_CONSTANT, borderValue=0)
        runs = np.ascontiguousarray(runs[: h - 6, : w - 6])
        count = cv2.countNonZero(runs)
        if count == 0 or count > max(4096, (h * w) // 64):
            continue
        pts = cv2.findNonZero(runs).reshape(-1, 2)
        xs, ys = pts[:, 0].astype(np.intp), pts[:, 1].astype(np.intp)
        ok = np.ones(ys.size, dtype=bool)
        for dy in range(7):
            for dx in range(7):
                ok &= src[ys + dy, xs + dx] == _FINDER[dy, dx]
                if not ok.any():
                    break
            if not ok.any():
                break
        ys, xs = ys[ok], xs[ok]
        if ys.size < 2:
            continue
        x0, x1 = int(xs.min()), int(xs.max()) + 7
        y0, y1 = int(ys.min()), int(ys.max()) + 7
        side = max(x1 - x0, y1 - y0)
        if side > 177 + 8:
            continue
        # Finders sit on three corners, so the square from the top-left one
        # covers the symbol. Keep a margin for the quiet zone.
        x1, y1 = x0 + side, y0 + side
        out.append((max(0, x0 - 8), max(0, y0 - 8), min(w, x1 + 8), min(h, y1 + 8)))
    return out


def _plane_codes(plane: np.ndarray, sweep: _Sweep) -> list[str]:
    """QR texts in one 0/1 plane."""
    cv2 = sweep.cv2
    h, w = plane.shape
    if min(h, w) < 16:
        return []
    if sweep.deep:
        scales = (1, 2, 4) if max(h, w) <= _SMALL else (1, 2)
        return sweep.scaled(plane * 255, scales)
    found: list[str] = []
    for x0, y0, x1, y1 in _structured_boxes(plane):
        crop = np.ascontiguousarray(plane[y0:y1, x0:x1]) * 255
        side = max(crop.shape)
        if side <= _SMALL:
            vals = sweep.scaled(crop, (1, 2, 4))
        elif side <= _MEDIUM:
            vals = sweep.scaled(crop, (1, 2))
        elif side <= _LARGE:
            vals = sweep.scaled(crop, (1,))
        else:
            f = _LARGE / side
            small = cv2.resize(crop, (max(16, int(crop.shape[1] * f)), max(16, int(crop.shape[0] * f))), interpolation=cv2.INTER_AREA)
            vals = sweep.scaled(small, (1,))
        for val in vals:
            if val not in found:
                found.append(val)
    if not found:
        for x0, y0, x1, y1 in _finder_boxes(plane):
            crop = np.ascontiguousarray(plane[y0:y1, x0:x1]) * 255
            for val in sweep.scaled(crop, (4, 2)):
                if val not in found:
                    found.append(val)
    return found


def _visible_codes(rgb: np.ndarray, sweep: _Sweep) -> list[str]:
    """QR printed in the picture itself, as a phone camera would read it."""
    cv2 = sweep.cv2
    gray = cv2.cvtColor(np.ascontiguousarray(rgb[:, :, :3]), cv2.COLOR_RGB2GRAY)
    h, w = gray.shape
    side = max(h, w)
    tries: list[np.ndarray] = []
    if side > _LARGE:
        f = _LARGE / side
        tries.append(cv2.resize(gray, (max(16, int(w * f)), max(16, int(h * f))), interpolation=cv2.INTER_AREA))
        if sweep.deep:
            tries.append(gray)
    else:
        tries.append(gray)
        if side <= _SMALL:
            tries.append(cv2.resize(gray, (w * 2, h * 2), interpolation=cv2.INTER_NEAREST))
    found: list[str] = []
    for im in tries:
        val = sweep.detect(im)
        if val and val not in found:
            found.append(val)
    return found


def qr_findings(
    rgba: np.ndarray,
    cre,
    *,
    deep: bool = False,
    visible: bool = True,
    planes: bool = True,
    on_cap: Callable[[], None] | None = None,
    expired: Callable[[], bool] | None = None,
    index: np.ndarray | None = None,
) -> list[HuntFinding]:
    """QR codes in the bit planes and in the picture.

    For a paletted image pass `index`. Its low bit planes are swept. The RGBA
    expansion of a palette has no independent sample bits, so its planes are
    swept only with deep.
    """
    out: list[HuntFinding] = []
    if rgba is None or rgba.ndim != 3 or min(rgba.shape[:2]) < 16:
        return out
    try:
        sweep = _Sweep(deep, on_cap, expired)
    except Exception:
        return out
    seen: set[str] = set()

    def add(qtext: str, method: str, evidence: str) -> None:
        if qtext in seen:
            return
        seen.add(qtext)
        hits = find_flags(qtext, cre)
        out.append(
            HuntFinding(
                family="qr",
                method=method,
                confidence=0.97 if hits else 0.9,
                evidence=evidence,
                text=qtext,
                flag_hit=bool(hits),
                extra={"flags": hits},
            )
        )

    # The picture is read first so the plane sweep cannot use up its detector
    # area. It is reported last, as before.
    shown = _visible_codes(rgba, sweep) if visible and rgba.shape[2] >= 3 else []

    if planes and index is not None and index.ndim == 2:
        for bit in (0, 1):
            plane = ((index >> bit) & 1).astype(np.uint8)
            for qtext in _plane_codes(plane, sweep):
                add(qtext, f"bitplane-index{bit}", "OpenCV QR on palette index bit plane")
        planes = deep
    c = min(rgba.shape[2], 4) if planes else 0
    for ch in range(c):
        chan = rgba[:, :, ch]
        for bit in (0, 1):
            plane = ((chan >> bit) & 1).astype(np.uint8)
            for qtext in _plane_codes(plane, sweep):
                add(qtext, f"bitplane-{_CH_NAMES[ch]}{bit}", "OpenCV QR on bit plane")
    if rgba.shape[2] >= 3:
        if planes:
            merged = ((rgba[:, :, 0] | rgba[:, :, 1] | rgba[:, :, 2]) & 1).astype(np.uint8)
            for qtext in _plane_codes(merged, sweep):
                add(qtext, "lsb-rgb", "OpenCV QR on RGB LSB")
    for qtext in shown:
        add(qtext, "visible", "OpenCV QR on the picture")
    return out
