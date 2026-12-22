from __future__ import annotations

TORCH_MISSING = (
    "PyTorch is required for training, ONNX export, and WMD scans that use --reference-dir. "
    "Install it with: pip install torch"
)


def require_torch():
    try:
        import torch
    except ImportError as exc:
        raise ImportError(TORCH_MISSING) from exc
    return torch
