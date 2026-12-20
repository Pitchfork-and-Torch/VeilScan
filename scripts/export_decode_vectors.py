"""Write the shared keyless-decode vectors: small planted files, a clean list, and a manifest.

    py -3 scripts/export_decode_vectors.py                 # rewrite tests/vectors/decode
    py -3 scripts/export_decode_vectors.py --clean-out DIR --clean-n 200

The manifest records what `veilscan.decode.decode_bytes` returns for each
file. `tests/test_decode_vectors.py` holds the engine to it. A second decoder
(the in-tab web app) checks itself against the same files, so the two cannot
drift apart unseen.

The plants are eval-only. The larger clean set is written outside git.
"""

from __future__ import annotations

import argparse
import hashlib
import io
import json
from pathlib import Path

import numpy as np
from PIL import Image

from veilscan.decode import decode_bytes
from veilscan.decode.container import plant_jpeg_com, plant_png_itxt, plant_png_text, plant_png_ztxt
from veilscan.decode.embed_text import embed_text_png_bytes
from veilscan.generators import synthetic_cover

ROOT = Path(__file__).resolve().parents[1]
DEST = ROOT / "tests" / "vectors" / "decode"
STYLES = ("sine", "smooth", "texture", "photo")


def _cover(seed: int, size: int = 64, style: str = "sine") -> np.ndarray:
    return synthetic_cover(size, size, np.random.default_rng(seed), style=style)


def _png(rgb: np.ndarray) -> bytes:
    buf = io.BytesIO()
    Image.fromarray(rgb).save(buf, format="PNG", optimize=False, compress_level=6)
    return buf.getvalue()


def _qr_bits(text: str, module: int, border: int = 2) -> np.ndarray:
    """A QR code as 0/1 with a quiet zone. 1 is a dark module."""
    import cv2

    code = (np.asarray(cv2.QRCodeEncoder.create().encode(text)) > 0).astype(np.uint8)
    core = code.shape[0]
    big = cv2.resize(code, (core * module, core * module), interpolation=cv2.INTER_NEAREST)
    return 1 - np.pad(big, border * module, constant_values=1)


def _bitplane_qr_patch(rgb: np.ndarray, text: str, module: int = 2) -> bytes:
    """A QR code in the red LSB plane of a centred patch."""
    bits = _qr_bits(text, module)
    side = bits.shape[0]
    at = (rgb.shape[0] - side) // 2
    out = np.ascontiguousarray(rgb.copy())
    region = out[at : at + side, at : at + side, 0]
    out[at : at + side, at : at + side, 0] = (region & np.uint8(0xFE)) | bits
    return _png(out)


def _bitplane_qr_plane(rgb: np.ndarray, text: str) -> bytes:
    """A QR code stretched over the whole red LSB plane."""
    import cv2

    code = (np.asarray(cv2.QRCodeEncoder.create().encode(text)) > 0).astype(np.uint8)
    h, w = rgb.shape[:2]
    big = cv2.resize(code, (w, h), interpolation=cv2.INTER_NEAREST)
    out = np.ascontiguousarray(rgb.copy())
    out[:, :, 0] = (out[:, :, 0] & np.uint8(0xFE)) | big
    return _png(out)


def planted() -> list[tuple[str, str, bytes]]:
    """(file name, what it is, bytes). Names are stable: the web app check reads them."""
    from veilscan.hunt.audio import plant_wav_info_utf16

    return [
        ("png-text-key-flag.png", "PNG tEXt, key Flag", plant_png_text(_cover(1), "meet at the north gate", key="Flag")),
        ("png-text-key-secret.png", "PNG tEXt, key Secret", plant_png_text(_cover(2), "the code is in the margin", key="Secret")),
        ("png-text-key-hint.png", "PNG tEXt, key Hint", plant_png_text(_cover(3), "look under the second stone", key="Hint")),
        ("png-text-key-comment.png", "PNG tEXt, key Comment", plant_png_text(_cover(4), "owner mark for the press kit", key="Comment")),
        ("png-ztxt-comment.png", "PNG zTXt, key Comment", plant_png_ztxt(_cover(5), "compressed note for the editor", key="Comment")),
        ("png-itxt-description.png", "PNG iTXt, key Description", plant_png_itxt(_cover(6), "a plain description of the scene", key="Description")),
        ("jpeg-com.jpg", "JPEG COM segment", plant_jpeg_com(_cover(7), "comment segment written by the author")),
        ("lsb-framed-sentence.png", "LSB r-bit0-msb, NUL-framed sentence", embed_text_png_bytes(_cover(8, style="photo"), "the quiet harbour lights are on")),
        ("lsb-token.png", "LSB r-bit0-msb, multi-part token", embed_text_png_bytes(_cover(9, style="photo"), "INV_WM:LEFT_EYE:2026")),
        ("lsb-rgb-lsb-first.png", "LSB rgb-bit0-lsb, NUL-framed sentence", embed_text_png_bytes(_cover(10, style="photo"), "a second layout for the same idea", layout_id="rgb-bit0-lsb")),
        ("lsb-short-token.png", "LSB short token PTQ:B7C: must be rejected", embed_text_png_bytes(_cover(11, style="photo"), "PTQ:B7C")),
        ("lsb-five-chars.png", "LSB framed 5-character message: must be rejected", embed_text_png_bytes(_cover(12, style="photo"), "abcde")),
        ("bitplane-qr-patch.png", "QR code in the red LSB plane of a patch", _bitplane_qr_patch(_cover(13, size=96, style="photo"), "WM:QR:1")),
        (
            "bitplane-qr-plane.png",
            "QR code over the whole red LSB plane: decode reads a QR only inside an LSB hotspot, hunt reads this one",
            _bitplane_qr_plane(_cover(15, size=128), "INV_WM:QR_PLANE:2026"),
        ),
        ("wav-info-note.wav", "WAV INFO note: a hunt target, keyless decode does not read it", plant_wav_info_utf16("a note in the wave header")),
        ("clean.png", "Clean PNG", _png(_cover(14, style="photo"))),
    ]


def clean_covers(n: int, size: int) -> list[tuple[str, bytes]]:
    out = []
    for i in range(n):
        style = STYLES[i % len(STYLES)]
        out.append((f"clean-{i:03d}-{style}.png", _png(_cover(5000 + i, size=size, style=style))))
    return out


def _row(name: str, data: bytes, about: str | None = None) -> dict:
    result = decode_bytes(data)
    row = {
        "name": name,
        "sha256": hashlib.sha256(data).hexdigest(),
        "found": bool(result.found),
        "text": result.text,
        "family": result.family,
        "layout": result.layout,
    }
    if about:
        row["about"] = about
    return row


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--dest", type=Path, default=DEST)
    ap.add_argument("--clean-n", type=int, default=24, help="clean covers in the committed list")
    ap.add_argument("--clean-size", type=int, default=64)
    ap.add_argument("--clean-out", type=Path, default=None, help="write a larger clean set here (outside git) and count false finds")
    args = ap.parse_args()

    if args.clean_out is not None:
        args.clean_out.mkdir(parents=True, exist_ok=True)
        rows = []
        for name, data in clean_covers(args.clean_n, args.clean_size):
            (args.clean_out / name).write_bytes(data)
            rows.append(_row(name, data))
        false_finds = [r["name"] for r in rows if r["found"]]
        (args.clean_out / "manifest.json").write_text(
            json.dumps({"n": len(rows), "false_finds": false_finds, "files": rows}, indent=2) + "\n", encoding="utf-8"
        )
        print(f"clean set: n={len(rows)} false finds={len(false_finds)}  {args.clean_out}")
        return 1 if false_finds else 0

    import veilscan

    dest = args.dest
    (dest / "clean").mkdir(parents=True, exist_ok=True)
    vectors = []
    for name, about, data in planted():
        (dest / name).write_bytes(data)
        vectors.append(_row(name, data, about))
    clean = []
    for name, data in clean_covers(args.clean_n, args.clean_size):
        (dest / "clean" / name).write_bytes(data)
        clean.append(_row(f"clean/{name}", data))
    manifest = {
        "schema_version": 1,
        "engine_version": veilscan.__version__,
        "note": "Expected output of veilscan.decode.decode_bytes. Regenerate with scripts/export_decode_vectors.py.",
        "vectors": vectors,
        "clean": clean,
    }
    (dest / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    found = sum(1 for v in vectors if v["found"])
    print(f"vectors: {len(vectors)} ({found} found)  clean: {len(clean)} ({sum(1 for c in clean if c['found'])} found)  {dest}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
