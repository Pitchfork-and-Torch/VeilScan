from __future__ import annotations

from pathlib import Path

import numpy as np

from veilscan.detectors.base import BaseDetector
from veilscan.registry import register
from veilscan.types import AnalyzeContext, DetectionResult

_SIZE = 128


def _checkpoint_dir(context: AnalyzeContext | None) -> Path:
    if context and context.checkpoint_dir:
        return Path(context.checkpoint_dir)
    return Path(__file__).resolve().parents[3] / "checkpoints"


def native_windows(image: np.ndarray, size: int = _SIZE) -> list[np.ndarray]:
    import cv2

    if image.ndim != 3 or image.shape[2] < 3:
        raise ValueError("RGB required")
    rgb = np.ascontiguousarray(image[..., :3])
    h, w = rgb.shape[:2]
    if h < size or w < size:
        return [cv2.resize(rgb, (size, size), interpolation=cv2.INTER_AREA)]
    if h == size and w == size:
        return [rgb]
    coords = [
        (0, 0),
        (0, w - size),
        (h - size, 0),
        (h - size, w - size),
        ((h - size) // 2, (w - size) // 2),
    ]
    out: list[np.ndarray] = []
    seen: set[tuple[int, int]] = set()
    for y, x in coords:
        y_i = int(max(0, y))
        x_i = int(max(0, x))
        key = (y_i, x_i)
        if key in seen:
            continue
        seen.add(key)
        tile = rgb[y_i : y_i + size, x_i : x_i + size]
        if tile.shape[0] == size and tile.shape[1] == size:
            out.append(tile)
    if out:
        return out
    return [cv2.resize(rgb, (size, size), interpolation=cv2.INTER_AREA)]


def _windows_nchw(image: np.ndarray) -> np.ndarray:
    windows = native_windows(image)
    stacked = np.stack([w.astype(np.float32) / 255.0 for w in windows], axis=0)
    return np.transpose(stacked, (0, 3, 1, 2))


def _infer_npz(path: Path, image: np.ndarray, kind: str) -> tuple[float, int]:
    from veilscan.models.numpy_infer import fsnet_lite_logits, load_npz, residual_cnn_logits, sigmoid

    batch = _windows_nchw(image)
    weights = load_npz(path)
    if kind == "residual_cnn":
        logits = residual_cnn_logits(weights, batch)
    else:
        logits = fsnet_lite_logits(weights, batch)
    prob = sigmoid(logits)
    return float(prob.mean()), int(prob.size)


class ResidualCNNDetector(BaseDetector):
    name = "residual_cnn"
    tier = "deep"
    requires_checkpoint = True

    def analyze(self, image: np.ndarray, context: AnalyzeContext | None = None) -> DetectionResult:
        ckpt = _checkpoint_dir(context) / "residual_cnn.npz"
        if not ckpt.is_file():
            return self.skip("no checkpoints/residual_cnn.npz (train with scripts/train_lite.py)")
        p, n_win = _infer_npz(ckpt, image, "residual_cnn")
        expl = f"Residual CNN (YeNet/SRNet-lite) p={p:.3f} from {ckpt.name} windows={n_win}."
        return DetectionResult(
            self.name,
            p,
            0.7,
            expl,
            extras={"ckpt": str(ckpt), "n_windows": n_win},
            tier=self.tier,
        ).clamp()


class FSNetLiteDetector(BaseDetector):
    name = "fsnet_lite"
    tier = "deep"
    requires_checkpoint = True

    def analyze(self, image: np.ndarray, context: AnalyzeContext | None = None) -> DetectionResult:
        ckpt = _checkpoint_dir(context) / "fsnet_lite.npz"
        if not ckpt.is_file():
            return self.skip("no checkpoints/fsnet_lite.npz (train with scripts/train_lite.py)")
        p, n_win = _infer_npz(ckpt, image, "fsnet_lite")
        expl = f"FSNet-lite (ASPM+DMSA) p={p:.3f} from {ckpt.name} windows={n_win}."
        return DetectionResult(
            self.name,
            p,
            0.75,
            expl,
            extras={"ckpt": str(ckpt), "n_windows": n_win},
            tier=self.tier,
        ).clamp()


def register_deep() -> None:
    register(ResidualCNNDetector())
    register(FSNetLiteDetector())
