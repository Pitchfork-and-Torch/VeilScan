from __future__ import annotations

from pathlib import Path

import numpy as np

_CACHE: dict[str, dict[str, np.ndarray]] = {}


def load_npz(path: str | Path) -> dict[str, np.ndarray]:
    src = Path(path)
    key = str(src.resolve())
    cached = _CACHE.get(key)
    if cached is not None:
        return cached
    with np.load(src) as data:
        weights = {name: np.array(data[name]) for name in data.files}
    _CACHE[key] = weights
    return weights


def conv2d(
    x: np.ndarray,
    weight: np.ndarray,
    bias: np.ndarray | None = None,
    stride: int = 1,
    padding: int = 0,
) -> np.ndarray:
    x = np.asarray(x, dtype=np.float32)
    weight = np.asarray(weight, dtype=np.float32)
    n, ic, height, width = x.shape
    oc, _, kh, kw = weight.shape
    if padding:
        x = np.pad(x, ((0, 0), (0, 0), (padding, padding), (padding, padding)))
        height += 2 * padding
        width += 2 * padding
    oh = (height - kh) // stride + 1
    ow = (width - kw) // stride + 1
    windows = np.lib.stride_tricks.sliding_window_view(x, (kh, kw), axis=(2, 3))
    windows = windows[:, :, ::stride, ::stride, :, :]
    cols = np.ascontiguousarray(windows.transpose(0, 1, 4, 5, 2, 3)).reshape(n, ic * kh * kw, oh * ow)
    out = np.matmul(weight.reshape(oc, ic * kh * kw), cols)
    if bias is not None:
        out = out + np.asarray(bias, dtype=np.float32).reshape(1, oc, 1)
    return out.reshape(n, oc, oh, ow).astype(np.float32, copy=False)


def batch_norm(
    x: np.ndarray,
    weight: np.ndarray,
    bias: np.ndarray,
    mean: np.ndarray,
    var: np.ndarray,
    eps: float = 1e-5,
) -> np.ndarray:
    scale = np.asarray(weight, dtype=np.float32) / np.sqrt(np.asarray(var, dtype=np.float32) + np.float32(eps))
    shift = np.asarray(bias, dtype=np.float32) - np.asarray(mean, dtype=np.float32) * scale
    return x * scale.reshape(1, -1, 1, 1) + shift.reshape(1, -1, 1, 1)


def leaky_relu(x: np.ndarray, slope: float = 0.1) -> np.ndarray:
    return np.where(x > 0, x, x * np.float32(slope)).astype(np.float32, copy=False)


def avg_pool2(x: np.ndarray) -> np.ndarray:
    return (
        x[:, :, 0::2, 0::2] + x[:, :, 0::2, 1::2] + x[:, :, 1::2, 0::2] + x[:, :, 1::2, 1::2]
    ) * np.float32(0.25)


def avg_pool5(x: np.ndarray) -> np.ndarray:
    n, c, height, width = x.shape
    padded = np.pad(x, ((0, 0), (0, 0), (2, 2), (2, 2)))
    out = np.zeros((n, c, height, width), dtype=np.float32)
    for ky in range(5):
        for kx in range(5):
            out += padded[:, :, ky : ky + height, kx : kx + width]
    return out / np.float32(25.0)


def max_pool3(x: np.ndarray) -> np.ndarray:
    n, c, height, width = x.shape
    padded = np.pad(x, ((0, 0), (0, 0), (1, 1), (1, 1)), constant_values=-np.inf)
    out = np.full((n, c, height, width), -np.inf, dtype=np.float32)
    for ky in range(3):
        for kx in range(3):
            out = np.maximum(out, padded[:, :, ky : ky + height, kx : kx + width])
    return out


def bilinear_resize(x: np.ndarray, out_h: int, out_w: int) -> np.ndarray:
    n, c, height, width = x.shape
    scale_y = np.float32(height) / np.float32(out_h)
    scale_x = np.float32(width) / np.float32(out_w)
    ys = np.maximum(scale_y * (np.arange(out_h, dtype=np.float32) + 0.5) - 0.5, 0)
    xs = np.maximum(scale_x * (np.arange(out_w, dtype=np.float32) + 0.5) - 0.5, 0)
    y0 = np.minimum(ys.astype(np.int32), height - 1)
    x0 = np.minimum(xs.astype(np.int32), width - 1)
    y1 = np.minimum(y0 + 1, height - 1)
    x1 = np.minimum(x0 + 1, width - 1)
    wy = (ys - y0.astype(np.float32)).reshape(1, 1, out_h, 1)
    wx = (xs - x0.astype(np.float32)).reshape(1, 1, 1, out_w)
    top = x[:, :, y0, :][:, :, :, x0] * (1.0 - wx) + x[:, :, y0, :][:, :, :, x1] * wx
    bot = x[:, :, y1, :][:, :, :, x0] * (1.0 - wx) + x[:, :, y1, :][:, :, :, x1] * wx
    return (top * (1.0 - wy) + bot * wy).astype(np.float32, copy=False)


def _dct_1d(x: np.ndarray, axis: int) -> np.ndarray:
    moved = np.moveaxis(x, axis, -1)
    n = moved.shape[-1]
    mirrored = np.concatenate([moved, np.flip(moved, axis=-1)], axis=-1)
    spectrum = np.fft.fft(mirrored.astype(np.float64), axis=-1).real[..., :n]
    k = np.arange(n, dtype=np.float64)
    spectrum = spectrum * (2.0 * np.cos(np.pi * k / (2.0 * n)))
    return np.moveaxis(spectrum.astype(np.float32), -1, axis)


def dct2(x: np.ndarray) -> np.ndarray:
    return _dct_1d(_dct_1d(x, -2), -1)


def idct2(x: np.ndarray) -> np.ndarray:
    work = np.asarray(x, dtype=np.float64)
    n0 = work.shape[-2]
    n1 = work.shape[-1]
    k0 = np.arange(n0, dtype=np.float64).reshape(1, 1, n0, 1)
    k1 = np.arange(n1, dtype=np.float64).reshape(1, 1, 1, n1)
    y = work / np.maximum(2.0 * np.cos(np.pi * k0 / (2.0 * n0)), 1e-6)
    y = y / np.maximum(2.0 * np.cos(np.pi * k1 / (2.0 * n1)), 1e-6)
    mirrored_y = np.concatenate([y, np.flip(y, axis=-2)], axis=-2)
    rows = np.fft.ifft(mirrored_y, axis=-2).real[..., :n0, :]
    mirrored_x = np.concatenate([rows, np.flip(rows, axis=-1)], axis=-1)
    return np.fft.ifft(mirrored_x, axis=-1).real[..., :n1].astype(np.float32)


def lsb_planes(x: np.ndarray) -> np.ndarray:
    return np.mod(np.round(x * np.float32(255.0)), np.float32(2.0)).astype(np.float32)


def mean_std_pool(z: np.ndarray) -> np.ndarray:
    mean = z.mean(axis=(2, 3))
    var = (z * z).mean(axis=(2, 3)) - mean * mean
    std = np.sqrt(np.maximum(var, np.float32(1e-6)))
    return np.concatenate([mean, std], axis=1)


def residual_cnn_logits(weights: dict[str, np.ndarray], x: np.ndarray) -> np.ndarray:
    bits = lsb_planes(x)
    z = np.concatenate([x, bits], axis=1)
    z = batch_norm(
        conv2d(z, weights["hp.weight"], None, padding=2),
        weights["hp_bn.weight"],
        weights["hp_bn.bias"],
        weights["hp_bn.running_mean"],
        weights["hp_bn.running_var"],
    )
    z = leaky_relu(z)
    z = leaky_relu(
        batch_norm(
            conv2d(z, weights["block.1.weight"], weights["block.1.bias"], padding=1),
            weights["block.2.weight"],
            weights["block.2.bias"],
            weights["block.2.running_mean"],
            weights["block.2.running_var"],
        )
    )
    z = avg_pool2(z)
    z = leaky_relu(
        batch_norm(
            conv2d(z, weights["block.5.weight"], weights["block.5.bias"], padding=1),
            weights["block.6.weight"],
            weights["block.6.bias"],
            weights["block.6.running_mean"],
            weights["block.6.running_var"],
        )
    )
    z = avg_pool2(z)
    z = leaky_relu(
        batch_norm(
            conv2d(z, weights["block.9.weight"], weights["block.9.bias"], padding=1),
            weights["block.10.weight"],
            weights["block.10.bias"],
            weights["block.10.running_mean"],
            weights["block.10.running_var"],
        )
    )
    feat = mean_std_pool(z)
    return (feat @ weights["head.weight"].T + weights["head.bias"]).reshape(-1).astype(np.float32)


def fsnet_lite_logits(weights: dict[str, np.ndarray], x: np.ndarray) -> np.ndarray:
    bits = lsb_planes(x)
    blur = avg_pool5(x)
    hp = (x - blur) * np.float32(16.0)
    stem = np.concatenate([x, bits, hp], axis=1)
    freq = dct2(stem)
    gate = np.asarray(weights["aspm.gate"], dtype=np.float32)
    mask = bilinear_resize(1.0 / (1.0 + np.exp(-gate)), x.shape[-2], x.shape[-1])
    residual = idct2(freq * mask)
    fused = np.concatenate([stem, residual, max_pool3(residual)], axis=1)
    z = leaky_relu(
        batch_norm(
            conv2d(fused, weights["aspm.fuse.weight"], weights["aspm.fuse.bias"], padding=1),
            weights["aspm.fuse_bn.weight"],
            weights["aspm.fuse_bn.bias"],
            weights["aspm.fuse_bn.running_mean"],
            weights["aspm.fuse_bn.running_var"],
        )
    )
    z = leaky_relu(
        batch_norm(
            conv2d(z, weights["backbone.0.weight"], weights["backbone.0.bias"], stride=2, padding=1),
            weights["backbone.1.weight"],
            weights["backbone.1.bias"],
            weights["backbone.1.running_mean"],
            weights["backbone.1.running_var"],
        )
    )
    z = leaky_relu(
        batch_norm(
            conv2d(z, weights["backbone.3.weight"], weights["backbone.3.bias"], stride=2, padding=1),
            weights["backbone.4.weight"],
            weights["backbone.4.bias"],
            weights["backbone.4.running_mean"],
            weights["backbone.4.running_var"],
        )
    )
    z = leaky_relu(
        batch_norm(
            conv2d(z, weights["backbone.6.weight"], weights["backbone.6.bias"], stride=2, padding=1),
            weights["backbone.7.weight"],
            weights["backbone.7.bias"],
            weights["backbone.7.running_mean"],
            weights["backbone.7.running_var"],
        )
    )
    _, _, height, width = z.shape
    yy = np.arange(height, dtype=np.float32).reshape(1, 1, height, 1)
    xx = np.arange(width, dtype=np.float32).reshape(1, 1, 1, width)
    feats = []
    uv = np.asarray(weights["dmsa.uv"], dtype=np.float32)
    for i in range(uv.shape[0]):
        u = float(uv[i, 0])
        v = float(uv[i, 1])
        basis = np.cos(np.pi * yy / height * (u + 0.5)) * np.cos(np.pi * xx / width * (v + 0.5))
        proj = z * basis.astype(np.float32)
        avg = proj.mean(axis=(-2, -1))
        high = proj.max(axis=(-2, -1))
        low = proj.min(axis=(-2, -1))
        feats.append((avg + high + low) / np.float32(3.0))
    desc = np.mean(np.stack(feats, axis=0), axis=0)
    hidden = leaky_relu(desc @ weights["dmsa.mlp.0.weight"].T + weights["dmsa.mlp.0.bias"])
    gain = 1.0 / (1.0 + np.exp(-(hidden @ weights["dmsa.mlp.2.weight"].T + weights["dmsa.mlp.2.bias"])))
    z = z * gain[:, :, None, None]
    feat = mean_std_pool(z)
    return (feat @ weights["head.weight"].T + weights["head.bias"]).reshape(-1).astype(np.float32)


def sigmoid(logits: np.ndarray) -> np.ndarray:
    x = np.asarray(logits, dtype=np.float64)
    return (1.0 / (1.0 + np.exp(-x))).astype(np.float32)
