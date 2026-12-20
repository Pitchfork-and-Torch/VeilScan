"""v3 PNG structure: header size against the pixel data, CRC, and bytes after the image stream."""

from __future__ import annotations

import struct
import zlib
from pathlib import Path

from hunt_helpers import cover, hit_methods, methods, png_bytes, png_chunk
from veilscan.hunt import gym_plants as gp
from veilscan.hunt.pipeline import hunt_bytes, hunt_path
from veilscan.hunt.png_structure import ihdr_body, read_structure, row_stride


def test_read_structure_on_a_clean_png() -> None:
    data = png_bytes(cover(21, 64))
    st = read_structure(data)
    assert st is not None
    assert (st.width, st.height, st.depth, st.color) == (64, 64, 8, 2)
    assert st.stride == row_stride(64, 8, 2) == 1 + 64 * 3
    assert st.raw_bytes == st.expected
    assert st.stream_ended and not st.corrupt and not st.raw_capped
    assert st.bad_crc == [] and st.hidden_rows == 0 and st.surplus == b"" and st.after_zlib == b""
    assert [c.ctype for c in st.chunks][0] == b"IHDR" and st.chunks[-1].ctype == b"IEND"
    assert read_structure(b"not a png") is None


def test_clean_png_kinds_have_no_structure_hit() -> None:
    import io

    import numpy as np
    from PIL import Image

    rgb = cover(22, 48)
    variants = []
    for mode in ("RGB", "RGBA", "L", "P", "LA", "1"):
        buf = io.BytesIO()
        Image.fromarray(rgb).convert(mode).save(buf, "PNG")
        variants.append(buf.getvalue())
    buf = io.BytesIO()
    Image.fromarray(rgb).save(buf, "PNG", optimize=True)
    variants.append(buf.getvalue())
    buf = io.BytesIO()
    Image.fromarray((np.arange(48 * 48, dtype=np.uint16).reshape(48, 48) * 17)).save(buf, "PNG")
    variants.append(buf.getvalue())
    for data in variants:
        result = hunt_bytes(data)
        assert not [m for m in hit_methods(result) if m.startswith("structure/")], methods(result)
        assert result.status() == "empty", hit_methods(result)


def test_height_edit_with_fixed_crc_reveals_hidden_rows(tmp_path: Path) -> None:
    flag = "FLAG{png-hidden-rows}"
    data = gp.plant_png_height(cover(23), flag, fix_crc=True)
    assert flag.encode() not in data
    st = read_structure(data)
    assert st.bad_crc == [] and st.hidden_rows > 0
    src = tmp_path / "short.png"
    src.write_bytes(data)
    out = tmp_path / "out"
    result = hunt_path(src, out_dir=out)
    assert flag in result.flags
    finding = next(f for f in result.findings if f.method == "png-hidden-rows")
    assert finding.artifact_name == "png_full_size.png"
    assert (out / "png_full_size.png").is_file()
    assert finding.extra["recovered"][1] > finding.extra["declared"][1]
    flagged = next(f for f in result.findings if f.flag_hit)
    assert flagged.chain[0] == "png-hidden-rows"


def test_height_edit_with_stale_crc_recovers_the_size() -> None:
    flag = "FLAG{png-stale-crc}"
    data = gp.plant_png_height(cover(24), flag, fix_crc=False)
    st = read_structure(data)
    assert [c.ctype for c in st.bad_crc] == [b"IHDR"]
    assert st.recovered is not None and st.recovered[1] > st.height
    result = hunt_bytes(data)
    assert flag in result.flags
    assert {"structure/png-crc", "structure/png-size-recovered"} <= set(methods(result))


def test_width_edit_with_stale_crc_recovers_the_size() -> None:
    rgb = cover(25, 64, width=96)
    data = png_bytes(rgb)
    body = ihdr_body(80, 64, 8, 2)
    bad = data[:16] + body + data[29:]
    st = read_structure(bad)
    assert st.recovered == (96, 64)
    result = hunt_bytes(bad)
    found = next(f for f in result.findings if f.method == "png-size-recovered")
    assert found.extra == {"declared": [80, 64], "recovered": [96, 64]}


def test_bytes_after_the_image_stream() -> None:
    flag = "FLAG{png-after-idat}"
    data = gp.plant_png_after_idat(cover(26), flag)
    assert flag.encode() not in data
    result = hunt_bytes(data)
    assert flag in result.flags
    assert any(m in ("structure/png-after-zlib", "structure/png-idat-surplus") for m in methods(result))


def test_surplus_inside_the_zlib_stream() -> None:
    rgb = cover(27, 32)
    flag = "FLAG{png-idat-surplus}"
    raw = b"".join(b"\x00" + rgb[y].tobytes() for y in range(32)) + flag.encode()
    data = (
        b"\x89PNG\r\n\x1a\n"
        + png_chunk(b"IHDR", ihdr_body(32, 32, 8, 2))
        + png_chunk(b"IDAT", zlib.compress(raw, 9))
        + png_chunk(b"IEND", b"")
    )
    assert flag.encode() not in data
    st = read_structure(data)
    assert st.surplus == flag.encode() and st.hidden_rows == 0
    result = hunt_bytes(data)
    assert flag in result.flags
    assert "structure/png-idat-surplus" in methods(result)


def test_bad_crc_on_an_ancillary_chunk_is_reported() -> None:
    data = png_bytes(cover(28, 32))
    chunk = bytearray(png_chunk(b"tEXt", b"Comment\x00plain note"))
    chunk[-1] ^= 0xFF
    at = data.rindex(b"IEND") - 4
    result = hunt_bytes(data[:at] + bytes(chunk) + data[at:])
    crc = [f for f in result.findings if f.method == "png-crc"]
    assert len(crc) == 1 and crc[0].extra == {"chunk": "tEXt"}


def test_truncated_and_corrupt_streams_do_not_raise() -> None:
    data = png_bytes(cover(29, 64))
    for cut in (9, 20, 40, len(data) // 2, len(data) - 5):
        result = hunt_bytes(data[:cut])
        assert result.flags == []
    idat = data.index(b"IDAT")
    broken = bytearray(data)
    broken[idat + 10 : idat + 40] = b"\xff" * 30
    st = read_structure(bytes(broken))
    assert st is not None and (st.corrupt or st.bad_crc)
    hunt_bytes(bytes(broken))


def test_declared_height_is_not_trusted_for_memory() -> None:
    data = png_bytes(cover(30, 32))
    body = struct.pack(">IIBBBBB", 32, 2_000_000_000, 8, 2, 0, 0, 0)
    huge = data[:8] + png_chunk(b"IHDR", body) + data[33:]
    result = hunt_bytes(huge)
    assert result.complete is False


def _with_rows_after(data: bytes, extra: bytes) -> bytes:
    """The same PNG with more filtered rows inside its image stream."""
    st = read_structure(data)
    idat = b"".join(data[c.offset + 8 : c.offset + 8 + c.length] for c in st.chunks if c.ctype == b"IDAT")
    raw = zlib.decompress(idat)
    return data[:33] + png_chunk(b"IDAT", zlib.compress(raw + extra, 6)) + data[-12:]


def test_hidden_rows_of_a_cut_picture_are_rebuilt_in_full() -> None:
    import numpy as np

    rgb = np.random.default_rng(31).integers(0, 256, (600, 96, 3), dtype=np.uint8)
    full = png_bytes(rgb)
    st = read_structure(full)
    cut = full[:8] + png_chunk(b"IHDR", ihdr_body(96, 20, st.depth, st.color, st.interlace)) + full[33:]
    result = hunt_bytes(cut)
    finding = next(f for f in result.findings if f.method == "png-hidden-rows")
    assert finding.extra == {"declared": [96, 20], "recovered": [96, 600]}
    assert result.complete


def test_hidden_rows_from_a_small_file_are_capped_and_named() -> None:
    data = png_bytes(cover(32, 64))
    stride = row_stride(64, 8, 2)
    rows = 60000
    bomb = _with_rows_after(data, b"\x00" * (stride * rows))
    assert len(bomb) < 64 * 1024
    result = hunt_bytes(bomb)
    finding = next(f for f in result.findings if f.method == "png-hidden-rows")
    limit = result.budget["limits"]["max_inflate_bytes"]
    assert finding.extra["recovered"] == [64, 64 + rows]
    assert finding.extra["rebuilt"] == [64, 64 + limit // stride]
    assert not result.complete
    skip = next(s for s in result.budget["skipped"] if s["what"] == "PNG rows past the declared height")
    assert f"{rows - limit // stride} of {rows} hidden rows not hunted" in skip["why"]
    assert result.status() == "findings" and not result.flags
