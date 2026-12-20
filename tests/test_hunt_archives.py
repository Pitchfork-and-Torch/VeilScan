"""v3 archive and nested-file extraction: members are hunted, and a member is not reported twice."""

from __future__ import annotations

import gzip
import io
import tarfile
import zipfile
from pathlib import Path

import pytest

from hunt_helpers import cover, hit_methods, methods, png_bytes
from veilscan.decode.container import plant_png_ztxt, sniff_kind
from veilscan.hunt import archives
from veilscan.hunt import gym_plants as gp
from veilscan.hunt.budget import HuntBudget
from veilscan.hunt.pipeline import hunt_bytes, hunt_path


@pytest.mark.parametrize(
    "name,make,kind",
    [
        ("zip-in-zip", lambda flag: gp.plant_zip_in_zip(flag), "zip"),
        ("trailing-gzip", lambda flag: gp.plant_trailing_gzip(cover(11), flag), "png"),
        ("tar-member", lambda flag: gp.plant_tar_member(cover(12), flag), "tar"),
        ("xz-member", lambda flag: gp.plant_xz(flag), "xz"),
        ("bzip2-member", lambda flag: gp.plant_bzip2(flag), "bzip2"),
        ("depth3", lambda flag: gp.plant_depth3(cover(13), flag), "zip"),
    ],
)
def test_archive_rows(name: str, make, kind: str) -> None:
    flag = "FLAG{" + name + "}"
    data = make(flag)
    assert flag.encode() not in data
    assert sniff_kind(data) == kind
    result = hunt_bytes(data)
    assert flag in result.flags, methods(result)
    assert result.complete


def test_expand_reads_each_archive_kind() -> None:
    budget = HuntBudget.load()
    zb = io.BytesIO()
    with zipfile.ZipFile(zb, "w") as zf:
        zf.writestr("a.txt", "alpha")
        zf.writestr("dir/b.txt", "beta")
    assert [(m.name, m.data) for m in archives.expand(zb.getvalue(), "zip", budget)] == [("a.txt", b"alpha"), ("dir/b.txt", b"beta")]
    assert [m.data for m in archives.expand(gzip.compress(b"gamma"), "gzip", budget)] == [b"gamma"]
    tb = io.BytesIO()
    with tarfile.open(fileobj=tb, mode="w") as tf:
        info = tarfile.TarInfo("c.txt")
        info.size = 5
        tf.addfile(info, io.BytesIO(b"delta"))
    assert [(m.name, m.data) for m in archives.expand(tb.getvalue(), "tar", budget)] == [("c.txt", b"delta")]
    assert archives.expand(b"not an archive at all", "zip", budget) == []
    assert archives.expand(b"\x1f\x8b\x08\x00garbage", "gzip", budget) == []


def test_tar_never_writes_outside_memory(tmp_path: Path) -> None:
    tb = io.BytesIO()
    with tarfile.open(fileobj=tb, mode="w") as tf:
        info = tarfile.TarInfo("../../escape.txt")
        info.size = 4
        tf.addfile(info, io.BytesIO(b"FLAG"))
        link = tarfile.TarInfo("link")
        link.type = tarfile.SYMTYPE
        link.linkname = "/etc/passwd"
        tf.addfile(link)
    src = tmp_path / "t.tar"
    src.write_bytes(tb.getvalue())
    out = tmp_path / "out"
    hunt_path(src, out_dir=out)
    assert not (tmp_path.parent / "escape.txt").exists()
    written = [p for p in out.rglob("*") if p.is_file()]
    assert all(out in p.parents for p in written)
    assert not any(p.is_symlink() for p in out.rglob("*"))


def test_clean_zip_with_stored_members_has_no_hits() -> None:
    zb = io.BytesIO()
    with zipfile.ZipFile(zb, "w", zipfile.ZIP_STORED) as zf:
        zf.writestr("photo.png", png_bytes(cover(14)))
        zf.writestr("notes.gz", gzip.compress(b"plain notes, nothing hidden\n" * 20))
        zf.writestr("readme.txt", "an ordinary archive\n")
    result = hunt_bytes(zb.getvalue())
    assert result.status() == "empty", hit_methods(result)
    assert any(m == "carve/zip-member" for m in methods(result))


def test_member_of_a_trailing_zip_is_reported_once() -> None:
    flag = "FLAG{trailing-zip-member}"
    zb = io.BytesIO()
    with zipfile.ZipFile(zb, "w", zipfile.ZIP_STORED) as zf:
        zf.writestr("inner.png", plant_png_ztxt(cover(15), flag, key="Comment"))
    result = hunt_bytes(png_bytes(cover(16)) + zb.getvalue())
    assert result.flags == [flag]
    assert "carve/png" not in methods(result)
    assert sum(1 for f in result.findings if f.flag_hit) == 1


def test_zip_after_a_gzip_stream_is_still_read() -> None:
    zb = io.BytesIO()
    with zipfile.ZipFile(zb, "w", zipfile.ZIP_DEFLATED) as zf:
        zf.writestr("f.txt", "FLAG{zip-after-gzip} " * 8)
    data = gzip.compress(b"plain text in the first stream\n" * 10) + zb.getvalue()
    assert b"FLAG{zip-after-gzip}" not in data
    assert "FLAG{zip-after-gzip}" in hunt_bytes(data).flags


def test_encrypted_zip_member_is_named_not_guessed() -> None:
    # Flag bit 0 of the general-purpose field marks an encrypted member.
    zb = io.BytesIO()
    with zipfile.ZipFile(zb, "w", zipfile.ZIP_STORED) as zf:
        zf.writestr("secret.txt", b"\x8f\x11\x92\x07\x55\xaa\x31\x0c\x77\x10\x22\x3b\x9a")
    raw = bytearray(zb.getvalue())
    local = raw.find(b"PK\x03\x04")
    central = raw.find(b"PK\x01\x02")
    raw[local + 6] |= 1
    raw[central + 8] |= 1
    result = hunt_bytes(bytes(raw))
    assert result.flags == []
    text = " ".join(result.notes + [f.evidence for f in result.findings] + [f.text or "" for f in result.findings])
    assert "encrypted" in text.lower() or "password" in text.lower()


def test_same_child_is_hunted_once() -> None:
    inner = plant_png_ztxt(cover(17), "FLAG{one-child}", key="Comment")
    zb = io.BytesIO()
    with zipfile.ZipFile(zb, "w", zipfile.ZIP_DEFLATED) as zf:
        for k in range(6):
            zf.writestr(f"copy{k}.png", inner)
    result = hunt_bytes(zb.getvalue())
    assert result.flags == ["FLAG{one-child}"]
    assert sum(1 for f in result.findings if f.flag_hit) == 1
    assert result.budget["spent"]["children"] == 1
