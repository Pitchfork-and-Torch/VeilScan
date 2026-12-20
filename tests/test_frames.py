"""v3 frames and pages: a later frame of a GIF, APNG, TIFF, or WEBP is hunted like the first."""

from __future__ import annotations

import io

import numpy as np
import pytest
from PIL import Image

from hunt_helpers import cover, hit_methods, methods, skipped
from veilscan.hunt import gym_plants as gp
from veilscan.hunt.budget import HuntBudget
from veilscan.hunt.frames import FrameRead, frame_count, iter_frames, lossless_frames
from veilscan.hunt.pipeline import hunt_bytes


def _animation(fmt: str, n: int, size: int = 48, **kw) -> bytes:
    frames = [Image.fromarray(cover(100 + i, size)) for i in range(n)]
    buf = io.BytesIO()
    frames[0].save(buf, format=fmt, save_all=True, append_images=frames[1:], **kw)
    return buf.getvalue()


@pytest.mark.parametrize("fmt,kind", [("GIF", "gif"), ("PNG", "png"), ("TIFF", "tiff"), ("WEBP", "webp")])
def test_second_frame_qr_is_read(fmt: str, kind: str) -> None:
    flag = "FLAG{frame2-" + fmt.lower() + "}"
    data = gp.plant_frame2_qr(cover(31, 160), flag, fmt)
    assert flag.encode() not in data
    result = hunt_bytes(data)
    assert result.kind == kind
    assert flag in result.flags, methods(result)
    flagged = next(f for f in result.findings if f.flag_hit)
    assert flagged.chain[0] == "frame:2"
    info = next(f for f in result.findings if f.method == "frames")
    assert info.tier == "info"


@pytest.mark.parametrize("fmt", ["GIF", "PNG", "TIFF", "WEBP"])
def test_clean_animation_is_empty(fmt: str) -> None:
    kw = {"lossless": True} if fmt == "WEBP" else {}
    data = _animation(fmt, 4, **kw)
    result = hunt_bytes(data)
    assert result.status() == "empty", hit_methods(result)
    assert result.complete
    assert any(m == "structure/frames" for m in methods(result))


def test_single_frame_files_have_no_frame_finding() -> None:
    buf = io.BytesIO()
    Image.fromarray(cover(32, 48)).save(buf, "GIF")
    assert frame_count(buf.getvalue(), "gif") == 1
    assert "structure/frames" not in methods(hunt_bytes(buf.getvalue()))


def test_frame_cap_is_named() -> None:
    data = _animation("GIF", 24, size=32)
    assert frame_count(data, "gif") == 24
    result = hunt_bytes(data)
    assert result.complete is False
    assert any("frame" in row and "16" in row for row in skipped(result))
    result = hunt_bytes(data, budget=HuntBudget.load(max_frames=64))
    assert result.complete is True


def test_iter_frames_yields_later_distinct_frames() -> None:
    data = _animation("TIFF", 3)
    state = FrameRead()
    frames = list(iter_frames(data, "tiff", max_frames=16, max_pixels=10**7, state=state))
    assert [f.number for f in frames] == [2, 3]
    assert state.count == 3 and state.skipped is None
    assert all(f.rgba.shape == (48, 48, 4) for f in frames)
    assert lossless_frames(data, "tiff") and lossless_frames(b"", "png")
    assert not lossless_frames(b"", "gif") and not lossless_frames(b"", "webp")
    same = Image.fromarray(cover(33, 32))
    buf = io.BytesIO()
    same.save(buf, "TIFF", save_all=True, append_images=[same, same])
    assert list(iter_frames(buf.getvalue(), "tiff", max_frames=16, max_pixels=10**7)) == []


def test_oversize_frame_is_skipped_not_decoded() -> None:
    data = _animation("TIFF", 2, size=64)
    state = FrameRead()
    frames = list(iter_frames(data, "tiff", max_frames=16, max_pixels=1000, state=state))
    assert frames == []
    assert state.skipped and "pixel cap" in state.skipped


def test_tiff_page_lsb_text_is_read() -> None:
    from veilscan.decode.embed_text import embed_text_array

    flag = "FLAG{tiff-page2-lsb}"
    first = cover(34, 64)
    second = embed_text_array(cover(35, 64), flag)
    buf = io.BytesIO()
    Image.fromarray(first).save(buf, "TIFF", save_all=True, append_images=[Image.fromarray(np.asarray(second))])
    data = buf.getvalue()
    assert flag.encode() not in data
    result = hunt_bytes(data)
    assert flag in result.flags, methods(result)
