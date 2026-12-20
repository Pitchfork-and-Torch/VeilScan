"""Eval-only clean files for the hunt false-positive rate. Nothing is planted.

Every file here is an ordinary, unmodified file of its kind. A hunt that
reports a flag on one is wrong. A hunt that reports a hit (status not
`empty`) is counted against the hit false-positive bar.
"""

from __future__ import annotations

import base64
import gzip
import io
import json
import struct
import time
import zipfile
import zlib
from dataclasses import dataclass
from pathlib import Path

import numpy as np
from PIL import Image

from veilscan.generators import synthetic_cover

STYLES = ("sine", "smooth", "texture", "photo")
SIZES = (64, 96, 128, 192, 256, 384)

_WORDS = (
    "the quick brown fox jumps over the lazy dog while seven wizards quietly "
    "judge a box of fizzy pears and the harbour lights blink across cold water"
).split()


@dataclass
class Negative:
    name: str
    kind: str
    path: Path


def _cover(rng: np.random.Generator, i: int) -> np.ndarray:
    size = SIZES[i % len(SIZES)]
    width = size if i % 3 else size + 32
    return synthetic_cover(size, width, rng, style=STYLES[i % len(STYLES)])


def _save(arr_or_im, fmt: str, **kw) -> bytes:
    im = arr_or_im if isinstance(arr_or_im, Image.Image) else Image.fromarray(arr_or_im)
    buf = io.BytesIO()
    im.save(buf, format=fmt, **kw)
    return buf.getvalue()


def _prose(rng: np.random.Generator, n_words: int) -> str:
    words = [_WORDS[int(k)] for k in rng.integers(0, len(_WORDS), n_words)]
    lines = [" ".join(words[i : i + 12]) for i in range(0, len(words), 12)]
    return "\n".join(lines) + "\n"


def _camera_exif() -> Image.Exif:
    exif = Image.Exif()
    exif[0x010F] = "Acme Optical"
    exif[0x0110] = "AO-200"
    exif[0x0131] = "AO firmware 1.4.2"
    exif[0x0132] = "2024:03:09 14:21:07"
    exif[0x0112] = 1
    sub = exif.get_ifd(0x8769)
    sub[0x9003] = "2024:03:09 14:21:07"
    sub[0x829A] = (1, 250)
    sub[0x8827] = 200
    return exif


def _png(rng: np.random.Generator, i: int) -> bytes:
    rgb = _cover(rng, i)
    mode = i % 5
    if mode == 1:
        alpha = np.full(rgb.shape[:2], 255, dtype=np.uint8)
        return _save(np.dstack([rgb, alpha]), "PNG")
    if mode == 2:
        return _save(Image.fromarray(rgb).convert("L"), "PNG")
    if mode == 3:
        return _save(Image.fromarray(rgb).convert("P", palette=Image.ADAPTIVE, colors=64), "PNG")
    if mode == 4:
        from PIL.PngImagePlugin import PngInfo

        meta = PngInfo()
        meta.add_text("Software", "ExampleWriter 2.1")
        if i % 2:
            # What GIMP and ImageMagick leave in an exported PNG.
            meta.add_text("Comment", "Created with GIMP")
            body = _camera_exif().tobytes()
            rows = "\n".join(body.hex()[k : k + 72] for k in range(0, 2 * len(body), 72))
            meta.add_text("Raw profile type exif", f"\nexif\n{len(body):8d}\n{rows}\n", zip=True)
        return _save(rgb, "PNG", pnginfo=meta)
    return _save(rgb, "PNG")


def _jpeg(rng: np.random.Generator, i: int) -> bytes:
    rgb = _cover(rng, i)
    quality = (50, 65, 75, 85, 92, 95)[i % 6]
    kw: dict = {"quality": quality}
    mode = i % 4
    if mode == 1:
        kw["progressive"] = True
    elif mode == 2:
        kw["subsampling"] = 0
        kw["exif"] = _camera_exif()
    elif mode == 3:
        kw["optimize"] = True
        kw["dpi"] = (300, 300)
    return _save(rgb, "JPEG", **kw)


def _gif(rng: np.random.Generator, i: int) -> bytes:
    first = Image.fromarray(_cover(rng, i)).convert("P", palette=Image.ADAPTIVE, colors=128)
    if i % 4 == 3:
        second = Image.fromarray(np.ascontiguousarray(np.asarray(first.convert("RGB"))[::-1])).convert(
            "P", palette=Image.ADAPTIVE, colors=128
        )
        return _save(first, "GIF", save_all=True, append_images=[second], duration=120)
    return _save(first, "GIF")


def _webp(rng: np.random.Generator, i: int) -> bytes:
    rgb = _cover(rng, i)
    if i % 2:
        return _save(rgb, "WEBP", lossless=True)
    return _save(rgb, "WEBP", quality=(60, 80, 90)[i % 3])


def _tiff(rng: np.random.Generator, i: int) -> bytes:
    rgb = _cover(rng, i)
    if i % 4 == 1:
        return _save(rgb, "TIFF", compression="tiff_lzw")
    if i % 4 == 2:
        return _save(rgb, "TIFF", compression="tiff_adobe_deflate")
    if i % 4 == 3:
        return _save(Image.fromarray(rgb), "TIFF", save_all=True, append_images=[Image.fromarray(rgb[::-1].copy())])
    return _save(rgb, "TIFF")


def _pcm(rng: np.random.Generator, i: int, seconds: float = 0.5, rate: int = 8000) -> np.ndarray:
    t = np.arange(int(seconds * rate)) / rate
    tone = 0.4 * np.sin(2 * np.pi * (220 + 55 * (i % 8)) * t) + 0.2 * np.sin(2 * np.pi * (660 + 30 * (i % 5)) * t)
    noise = rng.normal(0.0, 0.02 + 0.01 * (i % 4), t.size)
    return np.clip((tone + noise) * 20000, -32768, 32767).astype(np.int16)


def _wav(rng: np.random.Generator, i: int) -> bytes:
    from veilscan.hunt.audio import encode_wav

    pcm = _pcm(rng, i)
    if i % 3 == 1:
        return encode_wav(np.stack([pcm, pcm[::-1]], axis=1), 8000, 16)
    if i % 3 == 2:
        return encode_wav(((pcm >> 8) + 128).astype(np.uint8), 8000, 8)
    return encode_wav(pcm, 8000, 16)


def _flac(rng: np.random.Generator, i: int) -> bytes:
    from veilscan.hunt.compressed_audio import encode_verbatim_flac

    comments = [("TITLE", "Field recording"), ("ENCODER", "reference 1.4")] if i % 2 else None
    return encode_verbatim_flac(_pcm(rng, i, seconds=0.25), 8000, comments=comments)


def _mp3(rng: np.random.Generator, i: int) -> bytes:
    """Silent MPEG-1 Layer III frames, with an ID3v2.3 title on odd rows."""
    frame = b"\xff\xfb\x90\x00" + b"\x00" * 413   # 128 kbit/s, 44.1 kHz, 417 bytes
    body = frame * (8 + i % 6)
    if i % 2 == 0:
        return body
    text = b"\x00" + b"Room tone " + str(i).encode("ascii")
    tag = b"TIT2" + struct.pack(">I", len(text)) + b"\x00\x00" + text
    size = len(tag)
    sync = bytes(((size >> 21) & 0x7F, (size >> 14) & 0x7F, (size >> 7) & 0x7F, size & 0x7F))
    return b"ID3" + bytes((3, 0, 0)) + sync + tag + body


def _pdf(rng: np.random.Generator, i: int) -> bytes:
    from veilscan.hunt.pdf import assemble_pdf

    text = " ".join(_WORDS[int(k)] for k in rng.integers(0, len(_WORDS), 8))
    ops = f"BT /F1 12 Tf 20 100 Td ({text}) Tj ET".encode("ascii")
    if i % 4 == 3:
        # A dark banner with a white title, as a letterhead has.
        ops = b"0.1 0.2 0.4 rg 0 120 300 24 re f BT /F1 12 Tf 1 g 20 126 Td (Quarterly note) Tj ET " + ops.replace(b"BT ", b"BT 0 g ", 1)
    if i % 2:
        packed = zlib.compress(ops)
        content = b"<< /Length %d /Filter /FlateDecode >>\nstream\n" % len(packed) + packed + b"\nendstream"
    else:
        content = b"<< /Length %d >>\nstream\n" % len(ops) + ops + b"\nendstream"
    info = b"<< /Title (Quarterly note) /Producer (ExampleWriter 2.1) /CreationDate (D:20240309142107Z) >>"
    objects = [
        b"<< /Type /Catalog /Pages 2 0 R >>",
        b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 144] /Contents 4 0 R "
        b"/Resources << /Font << /F1 << /Type /Font /Subtype /Type1 /BaseFont /Helvetica >> >> >> >>",
        content,
        info,
    ]
    blob, _xref = assemble_pdf(objects)
    return blob


def _zip(rng: np.random.Generator, i: int) -> bytes:
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", compression=zipfile.ZIP_DEFLATED if i % 2 else zipfile.ZIP_STORED) as zf:
        zf.writestr("notes.txt", _prose(rng, 60))
        if i % 3 == 0:
            zf.writestr("img/cover.png", _save(_cover(rng, i), "PNG"))
        if i % 3 == 1:
            zf.writestr("data.csv", "id,value\n" + "".join(f"{k},{int(v)}\n" for k, v in enumerate(rng.integers(0, 999, 40))))
    return buf.getvalue()


def _gzip(rng: np.random.Generator, i: int) -> bytes:
    buf = io.BytesIO()
    with gzip.GzipFile(fileobj=buf, mode="wb", mtime=0) as fh:
        fh.write(_prose(rng, 200 + 40 * i).encode("ascii"))
    return buf.getvalue()


def _text(rng: np.random.Generator, i: int) -> bytes:
    mode = i % 5
    if mode == 0:
        return _prose(rng, 300).encode("ascii")
    if mode == 1:
        rows = [{"id": int(k), "score": float(round(v, 3))} for k, v in enumerate(rng.random(40))]
        return json.dumps({"rows": rows, "note": "weekly export"}, indent=2).encode("ascii")
    if mode == 2:
        # An ordinary base64 attachment body. It decodes to bytes of no known kind.
        raw = base64.b64encode(rng.integers(0, 256, 600, dtype=np.uint8).tobytes()).decode()
        return ("Content-Transfer-Encoding: base64\n\n" + "\n".join(raw[k : k + 76] for k in range(0, len(raw), 76)) + "\n").encode()
    if mode == 3:
        digest = rng.integers(0, 256, 32, dtype=np.uint8).tobytes().hex()
        return f"sha256  {digest}  release.tar\nurl  https://example.org/a%20b?q=1%2B1\n".encode()
    return ("def area(w, h):\n    return w * h\n\nprint(area(3, 4))\n" * 6).encode()


def _random(rng: np.random.Generator, i: int) -> bytes:
    size = (4096, 65536, 262144, 1048576)[i % 4]
    return rng.integers(0, 256, size, dtype=np.uint8).tobytes()


_KINDS = (
    ("png", "png", _png),
    ("jpeg", "jpg", _jpeg),
    ("bmp", "bmp", lambda rng, i: _save(_cover(rng, i), "BMP")),
    ("gif", "gif", _gif),
    ("webp", "webp", _webp),
    ("tiff", "tiff", _tiff),
    ("wav", "wav", _wav),
    ("flac", "flac", _flac),
    ("mp3", "mp3", _mp3),
    ("pdf", "pdf", _pdf),
    ("zip", "zip", _zip),
    ("gzip", "gz", _gzip),
    ("text", "txt", _text),
    ("random", "bin", _random),
)


def write_negatives(out_dir: Path, n_per_kind: int = 16, seed: int = 20260) -> list[Negative]:
    out_dir.mkdir(parents=True, exist_ok=True)
    out: list[Negative] = []
    for k, (kind, ext, make) in enumerate(_KINDS):
        rng = np.random.default_rng(seed + 101 * k)
        for i in range(n_per_kind):
            name = f"{kind}-{i:02d}.{ext}"
            path = out_dir / name
            path.write_bytes(make(rng, i))
            out.append(Negative(name, kind, path))
    return out


def run_negatives(out_dir: Path, n_per_kind: int = 16, *, deep: bool = False, covers: Path | None = None) -> dict:
    """Hunt every clean file. Reports flag and hit false positives by kind."""
    from veilscan.hunt.pipeline import hunt_path

    t0 = time.perf_counter()
    files = write_negatives(out_dir, n_per_kind)
    if covers is not None:
        for path in sorted(p for p in Path(covers).rglob("*") if p.is_file()):
            files.append(Negative(path.name, "camera", path))
    rows = []
    by_kind: dict[str, dict[str, int]] = {}
    for item in files:
        result = hunt_path(item.path, deep=deep)
        hits = [f"{f.family}/{f.method}" for f in result.hits()]
        rows.append(
            {
                "name": item.name,
                "kind": item.kind,
                "status": result.status(),
                "flags": list(result.flags),
                "hits": hits,
                "complete": result.complete,
                "pass_errors": [row["what"] for row in result.budget.get("skipped", []) if row["why"].startswith("error")],
                "elapsed_ms": round(result.elapsed_ms, 1),
            }
        )
        slot = by_kind.setdefault(item.kind, {"n": 0, "flag_fp": 0, "hit_fp": 0})
        slot["n"] += 1
        slot["flag_fp"] += int(bool(result.flags))
        slot["hit_fp"] += int(result.status() != "empty")
    n = len(rows)
    flag_fp = sum(1 for r in rows if r["flags"])
    hit_fp = sum(1 for r in rows if r["status"] != "empty")
    return {
        "n": n,
        "deep": deep,
        "flag_fp": flag_fp,
        "hit_fp": hit_fp,
        "flag_fpr": flag_fp / n if n else 0.0,
        "hit_fpr": hit_fp / n if n else 0.0,
        "by_kind": by_kind,
        "wall_ms": round((time.perf_counter() - t0) * 1000.0, 1),
        "false_positives": [r for r in rows if r["status"] != "empty"],
        "cases": rows,
    }
