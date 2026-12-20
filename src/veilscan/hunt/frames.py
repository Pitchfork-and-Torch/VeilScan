"""Later frames and pages: GIF, APNG, animated WEBP, and multi-page TIFF.

The first frame is what the pixel passes already read. This yields the rest,
under a frame cap and a pixel cap, as decoded arrays.
"""

from __future__ import annotations

import hashlib
from dataclasses import dataclass
from io import BytesIO
from typing import Iterator

import numpy as np
from PIL import Image

from veilscan.hunt.image import image_arrays, png_pixel_copy

FRAME_KINDS = frozenset({"gif", "png", "webp", "tiff"})


@dataclass
class Frame:
    number: int                    # 1-based
    index: np.ndarray | None
    rgba: np.ndarray


@dataclass
class FrameRead:
    count: int = 0
    skipped: str | None = None     # why later frames were not read


def _open(data: bytes, kind: str) -> Image.Image:
    if kind == "png":
        data = png_pixel_copy(data, frames=True)
    return Image.open(BytesIO(data))


def frame_count(data: bytes, kind: str) -> int:
    if kind not in FRAME_KINDS:
        return 1
    if kind == "png" and b"acTL" not in data[:4096]:
        return 1
    try:
        return int(getattr(_open(data, kind), "n_frames", 1) or 1)
    except Exception:
        return 1


def lossless_frames(data: bytes, kind: str) -> bool:
    """True when a later frame keeps exact sample values."""
    if kind in ("png", "tiff"):
        return True
    # GIF frames come back composited over earlier ones, and WEBP animation
    # frames are blended, so bit-level content is not preserved.
    return False


def iter_frames(
    data: bytes,
    kind: str,
    *,
    max_frames: int,
    max_pixels: int,
    state: FrameRead | None = None,
) -> Iterator[Frame]:
    """Frames 2..N that differ from every earlier frame."""
    state = state if state is not None else FrameRead()
    try:
        im = _open(data, kind)
        total = int(getattr(im, "n_frames", 1) or 1)
    except Exception:
        return
    state.count = total
    if total < 2:
        return
    seen: set[str] = set()
    spent = 0
    for i in range(total):
        if i >= max_frames:
            state.skipped = f"frame cap {max_frames} of {total} frames"
            return
        try:
            im.seek(i)
            width, height = im.size
            if width * height > max_pixels or spent + width * height > max_pixels:
                state.skipped = f"frame pixel cap {max_pixels} reached at frame {i + 1} of {total}"
                return
            spent += width * height
            index, rgba, _notes = image_arrays(im)
        except Exception:
            state.skipped = f"frame {i + 1} of {total} did not decode"
            return
        arr = index if index is not None else rgba
        digest = hashlib.sha256(arr.tobytes()).hexdigest()
        if digest in seen:
            continue
        seen.add(digest)
        if i == 0:
            continue
        yield Frame(i + 1, index, rgba)
