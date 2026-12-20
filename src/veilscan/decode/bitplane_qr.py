"""QR / barcode recovery from an LSB bit plane. Uses OpenCV."""

from __future__ import annotations

import numpy as np


def _lsb_plane(rgb: np.ndarray, channel: int | None) -> np.ndarray:
    if channel is None:
        plane = (rgb[..., 0] & 1) | (rgb[..., 1] & 1) | (rgb[..., 2] & 1)
    else:
        plane = rgb[..., channel] & 1
    return (plane * 255).astype(np.uint8)


def _may_hold_code(plane: np.ndarray) -> bool:
    """False for a plane that reads as independent noise with no finder pattern.

    A QR code is blocks of equal bits, so its plane has far more equal
    neighbours than noise has, or (at one pixel per module) an exact finder
    pattern. A plane with neither cannot decode, and the detector is skipped.
    """
    from veilscan.hunt.bitplanes import _finder_boxes, _structured_boxes

    bits = (plane > 0).astype(np.uint8)
    return bool(_structured_boxes(bits)) or bool(_finder_boxes(bits))


def decode_lsb_qr(rgb: np.ndarray) -> list[str]:
    try:
        import cv2
    except Exception:
        return []
    if rgb is None or rgb.size == 0 or min(rgb.shape[:2]) < 16:
        return []
    det = cv2.QRCodeDetector()
    found: list[str] = []
    seen: set[str] = set()
    h, w = rgb.shape[:2]
    scales = (1, 2, 4) if max(h, w) <= 400 else (1, 2)
    for ch in (0, 1, 2, None):
        plane = _lsb_plane(rgb, ch)
        if not _may_hold_code(plane):
            continue
        for inv in (False, True):
            img = 255 - plane if inv else plane
            for sc in scales:
                if sc == 1:
                    im = img
                else:
                    im = cv2.resize(img, (w * sc, h * sc), interpolation=cv2.INTER_NEAREST)
                try:
                    val, _pts, _ = det.detectAndDecode(im)
                except Exception:
                    continue
                if val and val not in seen:
                    seen.add(val)
                    found.append(val)
    return found
