"""v2.6 MP3/FLAC metadata, verbatim FLAC LSB, spectrogram-letter OCR."""

import shutil
import struct

from typer.testing import CliRunner

from veilscan.cli import app
from veilscan.decode.container import sniff_kind
from veilscan.hunt.audio import plant_wav_glyphs
from veilscan.hunt.case import hunt_case
from veilscan.hunt.compressed_audio import id3_texts, plant_flac_comment, plant_flac_lsb, plant_mp3_id3
from veilscan.hunt.gym import write_gym
from veilscan.hunt.pipeline import hunt_bytes

runner = CliRunner()


def _syncsafe(n: int) -> bytes:
    return bytes(((n >> 21) & 0x7F, (n >> 14) & 0x7F, (n >> 7) & 0x7F, n & 0x7F))


def _id3(ver: int, flags: int, body: bytes) -> bytes:
    return b"ID3" + bytes((ver, 0, flags)) + _syncsafe(len(body)) + body


def _frame(fid: bytes, payload: bytes, ver: int) -> bytes:
    size = struct.pack(">I", len(payload)) if ver == 3 else _syncsafe(len(payload))
    return fid + size + b"\x00\x00" + payload


def test_id3_title_frame_does_not_hide_later_text() -> None:
    flag = "FLAG{tit2}"
    title = bytes((0,)) + flag.encode("latin-1")
    later = "FLAG{after-title}"
    comment = bytes((0,)) + b"eng" + later.encode("latin-1")
    body = _frame(b"TIT2", title, 3) + _frame(b"COMM", comment, 3)
    blob = _id3(3, 0, body)
    texts = id3_texts(blob)
    assert any(flag in text for text in texts)
    assert any(later in text for text in texts)
    result = hunt_bytes(blob, source="title.mp3")
    assert flag in result.flags
    assert later in result.flags


def test_id3v23_extended_header_is_skipped() -> None:
    flag = "FLAG{id3-ext-v23}"
    comment = bytes((0,)) + b"eng" + flag.encode("latin-1")
    frame = _frame(b"COMM", comment, 3)
    for ext_size, extra in ((6, b""), (10, b"\x00\x00\x00\x00")):
        ext = struct.pack(">I", ext_size) + b"\x00\x00" + b"\x00\x00\x00\x00" + extra
        assert len(ext) == 4 + ext_size
        blob = _id3(3, 0x40, ext + frame)
        assert any(flag in text for text in id3_texts(blob))
        assert flag in hunt_bytes(blob, source="ext.mp3").flags


def test_id3v24_extended_header_still_reads() -> None:
    flag = "FLAG{id3-ext-v24}"
    comment = bytes((0,)) + b"eng" + flag.encode("latin-1")
    ext = _syncsafe(6) + bytes((1, 0))
    blob = _id3(4, 0x40, ext + _frame(b"COMM", comment, 4))
    assert any(flag in text for text in id3_texts(blob))
    assert flag in hunt_bytes(blob, source="ext4.mp3").flags


def test_id3_utf16_is_not_plaintext_and_hunt_reads_it() -> None:
    flag = "FLAG{mp3-id3}"
    blob = plant_mp3_id3(flag)
    assert sniff_kind(blob) == "mp3"
    assert b"FLAG{" not in blob
    result = hunt_bytes(blob, source="id3.mp3")
    assert flag in result.flags
    assert any(f.method == "id3" for f in result.findings)


def test_flac_comment_and_verbatim_lsb(tmp_path) -> None:
    comment = plant_flac_comment("FLAG{flac-comment}")
    assert sniff_kind(comment) == "flac"
    commented = hunt_bytes(comment, source="c.flac")
    assert "FLAG{flac-comment}" in commented.flags
    assert any(f.method == "flac-comment" for f in commented.findings)

    flag = "FLAG{flac-lsb}"
    blob = plant_flac_lsb(flag)
    assert b"FLAG{" not in blob
    result = hunt_bytes(blob, source="lsb.flac")
    assert flag in result.flags
    assert any(str(f.method).startswith("pcm16") for f in result.findings)


def test_scan_refuses_audio_containers(tmp_path) -> None:
    mp3 = tmp_path / "a.mp3"
    flac = tmp_path / "a.flac"
    mp3.write_bytes(plant_mp3_id3("FLAG{mp3-id3}"))
    flac.write_bytes(plant_flac_comment("FLAG{flac-comment}"))
    for path, label in ((mp3, "mp3"), (flac, "flac")):
        scan = runner.invoke(app, ["scan", str(path)])
        assert scan.exit_code != 0
        assert "hunt" in scan.output.lower()
        assert label.upper() in scan.output or label in scan.output.lower()


def test_glyph_wav_has_no_plaintext_flag() -> None:
    flag = "FLAG{SPEC-INK}"
    blob = plant_wav_glyphs(flag)
    assert b"FLAG{" not in blob
    assert b"SPEC-INK" not in blob
    result = hunt_bytes(blob, source="ink.wav")
    if shutil.which("tesseract"):
        assert flag in result.flags
        assert any(f.method == "spectrogram-ocr" for f in result.findings)
    else:
        assert flag not in result.flags


def test_case_reads_mp3_and_flac(tmp_path) -> None:
    folder = tmp_path / "case"
    folder.mkdir()
    (folder / "note.mp3").write_bytes(plant_mp3_id3("FLAG{case-mp3}"))
    (folder / "note.flac").write_bytes(plant_flac_comment("FLAG{case-flac}"))
    (folder / "notes.txt").write_text("FLAG{not-audio}", encoding="utf-8")
    report = hunt_case(folder)
    assert report["flags"] == ["FLAG{case-flac}", "FLAG{case-mp3}"] or set(report["flags"]) == {
        "FLAG{case-flac}",
        "FLAG{case-mp3}",
    }
    assert "FLAG{not-audio}" not in report["flags"]


def test_gym_lists_audio_rows(tmp_path) -> None:
    names = {case.name for case in write_gym(tmp_path)}
    assert {"mp3-id3", "flac-comment", "flac-lsb", "wav-spectrogram-ocr"} <= names
