"""v3 EXIF text: UTF-16 tags, UserComment, and the embedded thumbnail."""

from __future__ import annotations

import io

from PIL import Image

from hunt_helpers import cover, hit_methods, jpeg_bytes, methods
from veilscan.hunt import gym_plants as gp
from veilscan.hunt.exif_text import decode_user_comment, exif_blocks, looks_utf16, read_exif
from veilscan.hunt.pipeline import hunt_bytes


def test_xp_comment_utf16_in_jpeg_png_webp() -> None:
    for fmt in ("jpeg", "png", "webp"):
        flag = "FLAG{exif-xp-" + fmt + "}"
        data = gp.plant_exif_xpcomment(cover(41), flag, fmt)
        assert flag.encode() not in data, fmt
        result = hunt_bytes(data)
        assert flag in result.flags, (fmt, methods(result))


def test_user_comment_unicode() -> None:
    flag = "FLAG{exif-user-comment}"
    data = gp.plant_exif_usercomment(cover(42), flag)
    assert flag.encode() not in data
    assert flag in hunt_bytes(data).flags


def test_thumbnail_is_extracted_and_hunted() -> None:
    flag = "FLAG{exif-thumbnail}"
    data = gp.plant_exif_thumbnail(cover(43, 128), flag)
    assert flag.encode() not in data
    result = hunt_bytes(data)
    assert flag in result.flags, methods(result)
    thumb = next(f for f in result.findings if f.method == "exif-thumbnail")
    flagged = next(f for f in result.findings if f.flag_hit)
    assert flagged.chain[0] == "exif-thumbnail"
    assert flagged.depth == 1
    assert thumb.tier == "info"


def test_clean_thumbnail_is_info_not_a_hit() -> None:
    """A camera writes a small copy of the picture into IFD1. That is not a hit."""
    import struct

    rgb = cover(44, 128)
    small = io.BytesIO()
    Image.fromarray(rgb).resize((40, 40)).save(small, "JPEG", quality=80)
    thumb = small.getvalue()
    ifd1 = 8 + 2 + 4
    thumb_at = ifd1 + 2 + 2 * 12 + 4
    tiff = b"II*\x00" + struct.pack("<I", 8) + struct.pack("<H", 0) + struct.pack("<I", ifd1)
    tiff += struct.pack("<H", 2)
    tiff += struct.pack("<HHII", 0x0201, 4, 1, thumb_at) + struct.pack("<HHII", 0x0202, 4, 1, len(thumb))
    tiff += struct.pack("<I", 0) + thumb
    payload = b"Exif\x00\x00" + tiff
    base = jpeg_bytes(rgb)
    data = base[:2] + b"\xff\xe1" + struct.pack(">H", len(payload) + 2) + payload + base[2:]
    result = hunt_bytes(data)
    assert result.flags == []
    thumbs = [f for f in result.findings if f.method == "exif-thumbnail"]
    assert thumbs and all(f.tier == "info" for f in thumbs)
    assert result.status() == "empty", hit_methods(result)


def test_read_exif_walks_ifds_with_bounds() -> None:
    data = gp.plant_exif_xpcomment(cover(45), "FLAG{walk}", "jpeg")
    blocks = exif_blocks(data, "jpeg")
    assert len(blocks) == 1
    start, end, _span = blocks[0]
    read = read_exif(data[start:end])
    assert any(t.name == "XPComment" and t.text == "FLAG{walk}" for t in read.texts)
    assert read_exif(b"") .texts == []
    assert read_exif(b"II*\x00\xff\xff\xff\xff").texts == []
    # An IFD that points at itself ends.
    loop = b"II*\x00\x08\x00\x00\x00" + b"\x00\x00" + b"\x08\x00\x00\x00"
    assert read_exif(loop).texts == []


def test_user_comment_prefixes() -> None:
    assert decode_user_comment(b"ASCII\x00\x00\x00hello", True) == "hello"
    assert decode_user_comment(b"UNICODE\x00" + "hi there".encode("utf-16-le"), True) == "hi there"
    assert decode_user_comment(b"UNICODE\x00" + "hi there".encode("utf-16-be"), False) == "hi there"
    assert looks_utf16("plain words".encode("utf-16-le"))
    assert not looks_utf16(b"plain words")


def test_clean_jpeg_with_plain_exif_has_no_flag() -> None:
    exif = Image.Exif()
    exif[0x0131] = "Example Editor 1.0"
    buf = io.BytesIO()
    Image.fromarray(cover(46)).save(buf, "JPEG", quality=90, exif=exif.tobytes())
    result = hunt_bytes(buf.getvalue())
    assert result.flags == []
    assert hunt_bytes(jpeg_bytes(cover(47))).status() == "empty"
