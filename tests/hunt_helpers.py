"""Shared helpers for the v3 hunt tests."""

from __future__ import annotations

import io
import json
import struct
import zlib
from pathlib import Path

import numpy as np
from PIL import Image

from veilscan.generators import synthetic_cover

ROOT = Path(__file__).resolve().parents[1]
MIB = 1024 * 1024


def cover(seed: int = 1, size: int = 96, style: str = "photo", width: int | None = None) -> np.ndarray:
    return synthetic_cover(size, width or size, np.random.default_rng(seed), style=style)


def png_bytes(rgb: np.ndarray) -> bytes:
    buf = io.BytesIO()
    Image.fromarray(rgb).save(buf, format="PNG")
    return buf.getvalue()


def jpeg_bytes(rgb: np.ndarray, quality: int = 90) -> bytes:
    buf = io.BytesIO()
    Image.fromarray(rgb).save(buf, format="JPEG", quality=quality)
    return buf.getvalue()


def png_chunk(tag: bytes, body: bytes) -> bytes:
    return struct.pack(">I", len(body)) + tag + body + struct.pack(">I", zlib.crc32(tag + body) & 0xFFFFFFFF)


def before_iend(png: bytes, chunk: bytes) -> bytes:
    at = png.rindex(b"IEND") - 4
    return png[:at] + chunk + png[at:]


def zeros_deflated(n: int) -> bytes:
    comp = zlib.compressobj(9)
    return comp.compress(b"\x00" * n) + comp.flush()


def methods(result) -> list[str]:
    return [f"{f.family}/{f.method}" for f in result.findings]


def hit_methods(result) -> list[str]:
    return [f"{f.family}/{f.method}" for f in result.hits()]


def skipped(result) -> list[str]:
    return [f"{row['what']}: {row['why']}" for row in result.budget["skipped"]]


def check_schema(doc, schema: dict, root: dict | None = None, where: str = "$") -> None:
    """Small JSON Schema check: type, const, enum, required, properties, items, $ref, pattern.

    Enough for the two published schemas. No third-party validator is needed.
    """
    import re

    root = root or schema
    if "$ref" in schema:
        target = root
        for part in schema["$ref"].lstrip("#/").split("/"):
            target = target[part]
        return check_schema(doc, target, root, where)
    if "const" in schema:
        assert doc == schema["const"], f"{where}: {doc!r} is not {schema['const']!r}"
    if "enum" in schema:
        assert doc in schema["enum"], f"{where}: {doc!r} not in {schema['enum']}"
    types = schema.get("type")
    if types:
        names = [types] if isinstance(types, str) else types
        py = {
            "object": dict, "array": list, "string": str, "boolean": bool,
            "integer": int, "number": (int, float), "null": type(None),
        }
        ok = any(
            isinstance(doc, py[name]) and not (name in ("integer", "number") and isinstance(doc, bool))
            for name in names
        )
        assert ok, f"{where}: {type(doc).__name__} is not {names}"
    if isinstance(doc, str) and "pattern" in schema:
        assert re.search(schema["pattern"], doc), f"{where}: {doc!r} does not match {schema['pattern']}"
    if isinstance(doc, (int, float)) and not isinstance(doc, bool):
        if "minimum" in schema:
            assert doc >= schema["minimum"], f"{where}: {doc} under {schema['minimum']}"
        if "maximum" in schema:
            assert doc <= schema["maximum"], f"{where}: {doc} over {schema['maximum']}"
    if isinstance(doc, dict):
        for key in schema.get("required", []):
            assert key in doc, f"{where}: missing {key}"
        for key, sub in schema.get("properties", {}).items():
            if key in doc:
                check_schema(doc[key], sub, root, f"{where}.{key}")
        extra = schema.get("additionalProperties")
        if isinstance(extra, dict):
            for key, value in doc.items():
                if key not in schema.get("properties", {}):
                    check_schema(value, extra, root, f"{where}.{key}")
    if isinstance(doc, list) and "items" in schema:
        for i, item in enumerate(doc):
            check_schema(item, schema["items"], root, f"{where}[{i}]")


def load_schema(name: str) -> dict:
    return json.loads((ROOT / "docs" / "schema" / name).read_text(encoding="utf-8"))
