"""Native JPEG JSteg extract. Optional jpeglib. Not F5/OutGuess."""

from __future__ import annotations

import struct
from io import BytesIO
from pathlib import Path
from typing import Iterator

import numpy as np

from veilscan.decode.jsteg import available, iter_jsteg_payloads
from veilscan.hunt.payloads import SAMPLE_BYTES, inspect_payload
from veilscan.hunt.types import HuntFinding


def jsteg_available() -> bool:
    return available()


def iter_jsteg_findings(
    data: bytes,
    source: str | None,
    cre,
    *,
    stop_on_flag: bool = False,
) -> Iterator[HuntFinding]:
    if not available():
        return
    src: str | bytes = source if source and Path(source).is_file() else data
    seen: set[str] = set()
    n_out = 0
    for layout, raw in iter_jsteg_payloads(src, max_bits=SAMPLE_BYTES * 8):
        if not raw:
            continue
        for hit in inspect_payload(raw, cre):
            text = str(hit.get("text") or "")
            flags = list(hit.get("flags") or [])
            key = layout + text[:160]
            if key in seen:
                continue
            seen.add(key)
            n_out += 1
            yield HuntFinding(
                family="jsteg",
                method=layout,
                confidence=float(hit.get("confidence") or 0.85),
                evidence=str(hit.get("kind") or "dct-ac-lsb"),
                text=text or None,
                flag_hit=bool(flags),
                extra={"flags": flags, "kind": hit.get("kind")},
            )
            if stop_on_flag and flags:
                return
            if n_out >= 16:
                return


# Rows past the declared height are looked for up to this many pixels in all.
_PROBE_PIXELS = 64_000_000
_MCU = 16


def hidden_rows(data: bytes, max_pixels: int = _PROBE_PIXELS) -> tuple[int, np.ndarray] | None:
    """(full height, RGB of the full frame) when scan data runs past the declared height.

    The frame header height is raised in an in-memory copy and the copy is
    decoded at 1/8 scale. Rows the scan has no data for come back as flat
    fill. Rows with picture content below the declared height mean the
    header hides them. One MCU row of slack is allowed for decoder padding.
    """
    from PIL import Image

    from veilscan.hunt.image import jpeg_data_short, jpeg_frame

    frame = jpeg_frame(data)
    if not frame or frame["scan_offset"] is None or jpeg_data_short(data) is not None:
        return None
    width, height = frame["width"], frame["height"]
    if width < 16 or height < 1:
        return None
    tall = min(65500, max_pixels // width)
    if tall < height + 4 * _MCU:
        return None
    at = frame["sof_offset"] + 5

    def patched(h: int) -> bytes:
        return data[:at] + struct.pack(">H", h) + data[at + 2 :]

    try:
        im = Image.open(BytesIO(patched(tall)))
        im.draft("L", (max(1, width // 8), max(1, tall // 8)))
        small = np.asarray(im.convert("L"), dtype=np.int16)
    except Exception:
        return None
    scale = tall / small.shape[0]
    first = int(np.ceil((((height + _MCU - 1) // _MCU) * _MCU + _MCU) / scale))
    below = small[first:]
    if below.shape[0] < 2:
        return None
    busy = np.flatnonzero(np.ptp(below, axis=1) > 6)
    if busy.size < max(2, int(np.ceil(2 * _MCU / scale))):
        return None
    full = int(min(tall, np.ceil((first + int(busy[-1]) + 1) * scale / _MCU) * _MCU))
    if full <= height + _MCU:
        return None
    try:
        rgb = np.asarray(Image.open(BytesIO(patched(full))).convert("RGB"), dtype=np.uint8)
    except Exception:
        return None
    return full, rgb
