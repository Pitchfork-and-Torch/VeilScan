from __future__ import annotations

from dataclasses import dataclass
from typing import Any

from veilscan.decode.container import lsb_safe_kind, sniff_kind
from veilscan.decode.layouts import DEFAULT_LAYOUT_ID
from veilscan.hide.carrier import (
    extract_lsb_frame,
    extract_png_chunk_frame,
    extract_trailer_frame,
    hide_bytes,
    hide_path,
)
from veilscan.hide.frame import HideFrame, pack_frame, unpack_frame


@dataclass
class HiddenPayload:
    present: bool
    method: str | None
    encrypted: bool
    text: str | None
    kind: str

    def to_json(self) -> dict[str, Any]:
        return {
            "present": self.present,
            "method": self.method,
            "encrypted": self.encrypted,
            "text": self.text,
            "kind": self.kind,
        }


def _locate_frame(data: bytes, kind: str, passphrase: str | None) -> tuple[HideFrame | None, str | None]:
    hit: HideFrame | None = None
    method = None
    if kind == "png":
        hit = extract_png_chunk_frame(data, passphrase=passphrase)
        if hit is not None:
            method = "png-chunk"
    if hit is None and lsb_safe_kind(kind):
        hit = extract_lsb_frame(data, passphrase=passphrase)
        if hit is not None:
            method = "lsb"
    if hit is None:
        hit = extract_trailer_frame(data, passphrase=passphrase)
        if hit is not None:
            method = "trailer"
    return hit, method


def probe_hidden(data: bytes, passphrase: str | None = None) -> HiddenPayload:
    kind = sniff_kind(data)
    hit, method = _locate_frame(data, kind, None)
    if hit is None:
        return HiddenPayload(False, None, False, None, kind)
    if hit.encrypted and passphrase:
        opened, opened_method = _locate_frame(data, kind, passphrase)
        if opened is not None and opened.text:
            return HiddenPayload(True, opened_method, True, opened.text, kind)
    return HiddenPayload(True, method, hit.encrypted, hit.text, kind)


def extract_hidden(data: bytes, passphrase: str | None = None) -> HiddenPayload:
    return probe_hidden(data, passphrase=passphrase)


__all__ = [
    "DEFAULT_LAYOUT_ID",
    "HiddenPayload",
    "HideFrame",
    "extract_hidden",
    "hide_bytes",
    "hide_path",
    "pack_frame",
    "probe_hidden",
    "unpack_frame",
]
