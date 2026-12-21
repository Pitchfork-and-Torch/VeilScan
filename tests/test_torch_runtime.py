"""PyTorch loads without oneDNN JIT when this process cannot map a JIT page."""

from __future__ import annotations

from pathlib import Path

from veilscan.torch_runtime import _mapped, import_torch

ROOT = Path(__file__).resolve().parents[1]


def test_mapped_rejects_null_and_map_failed() -> None:
    assert _mapped(None) is False
    assert _mapped(0) is False
    assert _mapped(-1) is False
    assert _mapped((1 << 64) - 1) is False
    assert _mapped(4096) is True


def test_entitlements_do_not_grant_jit() -> None:
    for name in ("VeilScan.entitlements", "VeilScanHelper.entitlements"):
        text = (ROOT / "macos" / name).read_text(encoding="utf-8")
        assert "<key>com.apple.security.cs.allow-jit</key>" not in text
        assert "<key>com.apple.security.cs.allow-unsigned-executable-memory</key>" not in text


def test_import_torch_keeps_onednn_when_jit_pages_work(monkeypatch) -> None:
    import veilscan.torch_runtime as runtime

    monkeypatch.setattr(runtime, "_jit_pages_allowed", lambda: True)
    torch = import_torch()
    mkldnn = getattr(getattr(torch, "backends", None), "mkldnn", None)
    if mkldnn is None or not mkldnn.is_available():
        return
    mkldnn.enabled = True
    import_torch()
    assert mkldnn.enabled is True


def test_import_torch_turns_onednn_off_when_jit_pages_are_blocked(monkeypatch) -> None:
    import veilscan.torch_runtime as runtime

    torch = import_torch()
    mkldnn = getattr(getattr(torch, "backends", None), "mkldnn", None)
    if mkldnn is None or not mkldnn.is_available():
        monkeypatch.setattr(runtime, "_jit_pages_allowed", lambda: False)
        import_torch()
        return
    previous = mkldnn.enabled
    monkeypatch.setattr(runtime, "_jit_pages_allowed", lambda: False)
    try:
        import_torch()
        assert mkldnn.enabled is False
    finally:
        mkldnn.enabled = previous
