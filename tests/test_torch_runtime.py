from __future__ import annotations

from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def test_entitlements_do_not_grant_jit() -> None:
    for name in ("VeilScan.entitlements", "VeilScanHelper.entitlements"):
        text = (ROOT / "macos" / name).read_text(encoding="utf-8")
        assert "<key>com.apple.security.cs.allow-jit</key>" not in text
        assert "<key>com.apple.security.cs.allow-unsigned-executable-memory</key>" not in text


def test_macos_bundle_does_not_copy_torch() -> None:
    text = (ROOT / "macos" / "build_app.sh").read_text(encoding="utf-8")
    assert "--exclude 'torch/'" in text
    assert "residual_cnn.npz" in text
    assert "fsnet_lite.npz" in text
    smoke = text.split("Checking the bundled runtime", 1)[-1]
    assert "PyTorch is present in the bundled runtime" in smoke
    assert "residual_cnn.npz" in smoke
