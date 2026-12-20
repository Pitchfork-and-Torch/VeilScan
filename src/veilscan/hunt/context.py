"""Hunt context: what a pass sees and how it reports.

One root context per input file. A nested payload (a zip member, an EXIF
thumbnail, an animation frame) gets a child context that shares the root's
result, flag list, budget, and finding ids.
"""

from __future__ import annotations

import hashlib
import re
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable

import numpy as np

from veilscan.decode.container import sniff_kind
from veilscan.hunt import tiers
from veilscan.hunt.budget import HuntBudget
from veilscan.hunt.flags import find_flags, find_flags_bytes
from veilscan.hunt.types import HuntFinding, HuntResult

ARCHIVE_KINDS = frozenset({"zip", "gzip", "bzip2", "xz", "tar"})
IMAGE_KINDS = frozenset({"png", "jpeg", "gif", "webp", "bmp", "tiff"})
RECURSE_KINDS = IMAGE_KINDS | {"wav", "pdf", "mp3", "flac"} | ARCHIVE_KINDS

# Child notes that only say "nothing here". The parent already says it.
_QUIET_NOTES = ("No container", "No PCM", "Spectrogram still", "F5/nsF5", "Bit-plane QR is not run")

_MIN_NESTED = 24
_MAX_LADDER_TEXT = 64 * 1024
_MAX_LADDERS = 400


def nested_ok(blob: bytes, kind: str) -> bool:
    """Reject carved garbage before a nested hunt touches PIL or OpenCV."""
    if kind == "wav":
        from veilscan.hunt.audio import parse_wav

        return parse_wav(blob) is not None
    if kind == "pdf":
        return blob.startswith(b"%PDF-") and b"%%EOF" in blob
    if kind == "flac":
        return blob.startswith(b"fLaC") and len(blob) > 42
    if kind == "mp3":
        from veilscan.decode.container import looks_like_mp3

        return looks_like_mp3(blob)
    if kind == "png":
        return b"IHDR" in blob[:24] and b"IEND" in blob
    if kind == "jpeg":
        return blob.startswith(b"\xff\xd8") and b"\xff\xd9" in blob
    if kind in ARCHIVE_KINDS:
        return True
    from veilscan.hunt.image import declared_size

    size = declared_size(blob)
    if size is None or not (0 < size[0] <= 4096 and 0 < size[1] <= 4096):
        return False
    try:
        import io
        import warnings

        from PIL import Image

        with warnings.catch_warnings():
            warnings.simplefilter("ignore")
            Image.open(io.BytesIO(blob)).load()
    except Exception:
        return False
    return True


@dataclass
class _Shared:
    """State owned by the root and shared with every child context."""

    result: HuntResult
    budget: HuntBudget
    cre: re.Pattern[str]
    flag_re: str | None
    stop_on_flag: bool
    deep: bool
    wordlist: Path | None
    run_child: Callable[["HuntContext"], None]
    flags: list[str] = field(default_factory=list)
    seen_flags: set[str] = field(default_factory=set)
    seen_nested: set[str] = field(default_factory=set)
    next_id: int = 1
    ladders: int = 0


@dataclass
class HuntContext:
    data: bytes
    kind: str
    source: str | None
    dest: Path | None
    depth: int
    shared: _Shared
    labels: tuple[str, ...] = ()
    parent_id: str | None = None
    lossless: bool = True
    _pixels: tuple[np.ndarray | None, np.ndarray | None] | None = None
    _pixels_given: bool = False
    # True for a child made of decoded pixels only (a frame, rebuilt rows).
    # Only the pixel passes run on it: there are no file bytes to read.
    pixels_only: bool = False
    state: dict[str, Any] = field(default_factory=dict)

    # -- shared views -----------------------------------------------------
    @property
    def result(self) -> HuntResult:
        return self.shared.result

    @property
    def budget(self) -> HuntBudget:
        return self.shared.budget

    @property
    def cre(self) -> re.Pattern[str]:
        return self.shared.cre

    @property
    def deep(self) -> bool:
        return self.shared.deep

    @property
    def wordlist(self) -> Path | None:
        return self.shared.wordlist

    @property
    def stop_on_flag(self) -> bool:
        return self.shared.stop_on_flag

    @property
    def flags(self) -> list[str]:
        return self.shared.flags

    @property
    def label(self) -> str | None:
        return self.labels[-1] if self.labels else None

    # -- reporting --------------------------------------------------------
    def add_flags(self, hits: list[str]) -> None:
        for flag in hits:
            if flag not in self.shared.seen_flags:
                self.shared.seen_flags.add(flag)
                self.shared.flags.append(flag)

    def note(self, text: str) -> None:
        if self.labels:
            if text.startswith(_QUIET_NOTES):
                return
            text = f"{self.labels[-1]}: {text}"
        if text not in self.result.notes:
            self.result.notes.append(text)

    def artifact(self, name: str) -> None:
        if name not in self.result.artifacts:
            self.result.artifacts.append(name)

    def done(self) -> bool:
        """True when the hunt should stop: a flag under --stop-on-flag, or the wall budget."""
        if self.shared.stop_on_flag and self.shared.flags:
            return True
        if self.budget.expired():
            self.budget.skip("remaining passes", f"wall budget {self.budget.wall_ms} ms")
            return True
        return False

    def emit(
        self,
        finding: HuntFinding,
        parent: str | None = None,
        *,
        flags: list[str] | None = None,
        ladder: bool = True,
    ) -> str:
        """Record a finding. Returns its id.

        Flags come from `flags`, else from extra["flags"], else from the text.
        A text finding with no flag is also run through the decode ladder.
        """
        shared = self.shared
        if flags is not None:
            self.add_flags(flags)
        else:
            extra_flags = list((finding.extra or {}).get("flags") or [])
            if extra_flags:
                self.add_flags(extra_flags)
            elif finding.text:
                self.add_flags(find_flags(finding.text, shared.cre))
        finding.id = f"f{shared.next_id}"
        shared.next_id += 1
        finding.parent = parent or self.parent_id
        finding.depth = self.depth
        finding.chain = [*self.labels, *finding.chain] if finding.chain else [*self.labels, f"{finding.family}/{finding.method}"]
        if self.labels:
            prefix = "".join(f"{label}: " for label in self.labels)
            finding.evidence = f"{prefix}{finding.evidence}"[:500]
            extra = dict(finding.extra or {})
            extra["nested"] = " > ".join(self.labels)
            finding.extra = extra
        if not finding.tier:
            finding.tier = tiers.classify(finding)
        shared.result.findings.append(finding)
        if ladder and finding.text and not finding.flag_hit and finding.family != "transform":
            self.ladder_text(finding.text, finding.id, f"{finding.family}/{finding.method}")
        return finding.id

    # -- layered decode ---------------------------------------------------
    def ladder_text(self, text: str, parent: str | None, origin: str) -> None:
        self._ladder(text.encode("utf-8", "replace"), parent, origin, xor=False)

    def ladder_blob(self, raw: bytes, parent: str | None, origin: str, *, xor: bool = True) -> None:
        self._ladder(raw, parent, origin, xor=xor)

    def _ladder(self, raw: bytes, parent: str | None, origin: str, *, xor: bool) -> None:
        from veilscan.hunt.transforms import ladder, xor_scan

        shared = self.shared
        if not raw or shared.ladders >= _MAX_LADDERS:
            return
        shared.ladders += 1
        found = ladder(raw[:_MAX_LADDER_TEXT], shared.cre)
        if xor:
            found.extend(xor_scan(raw, shared.cre))
        for item in found:
            steps = "+".join(item.chain)
            if item.flags:
                new = [f for f in item.flags if f not in shared.seen_flags]
                if not new:
                    continue
                self.emit(
                    HuntFinding(
                        family="transform",
                        method=steps,
                        confidence=0.95,
                        evidence=f"{origin} decoded with {' then '.join(item.chain)}",
                        text=item.data.decode("utf-8", "replace")[:4096],
                        flag_hit=True,
                        extra={"flags": list(item.flags), "origin": origin},
                        chain=[origin, *item.chain],
                    ),
                    parent=parent,
                    ladder=False,
                )
            else:
                self.child(item.data, f"{origin}|{steps}", parent=parent)

    # -- nested hunts -----------------------------------------------------
    def child(
        self,
        blob: bytes,
        label: str,
        parent: str | None = None,
        *,
        trusted: bool = False,
        lossless: bool | None = None,
        pixels: tuple[np.ndarray | None, np.ndarray | None] | None = None,
    ) -> bool:
        """Hunt a nested payload now. Returns True when it ran.

        A blob that already shows a plaintext flag is skipped: the caller has
        reported that flag. `trusted` marks a payload this hunt built itself
        (a frame, a rebuilt image), which skips the garbage checks.
        """
        shared = self.shared
        budget = shared.budget
        if len(blob) < _MIN_NESTED:
            return False
        if not trusted and find_flags_bytes(blob, shared.cre):
            return False
        kind = sniff_kind(blob)
        if kind not in RECURSE_KINDS:
            return False
        if self.depth >= budget.max_depth:
            budget.skip(f"nested {kind} in {label}", f"depth cap {budget.max_depth}")
            return False
        if not trusted:
            if len(blob) > budget.max_inflate_bytes:
                budget.skip(f"nested {kind} in {label}", f"size over {budget.max_inflate_bytes} bytes")
                return False
            if not nested_ok(blob, kind):
                return False
        digest = hashlib.sha256(blob).hexdigest()
        if digest in shared.seen_nested:
            return False
        if not budget.take_child():
            budget.skip("nested hunts", f"child cap {budget.max_children}")
            return False
        shared.seen_nested.add(digest)
        ctx = HuntContext(
            data=blob,
            kind=kind,
            source=f"{self.source or 'blob'}!{label}",
            dest=None,
            depth=self.depth + 1,
            shared=shared,
            labels=(*self.labels, label),
            parent_id=parent or self.parent_id,
            lossless=self.lossless if lossless is None else lossless,
        )
        if pixels is not None:
            ctx._pixels = pixels
            ctx._pixels_given = True
        shared.run_child(ctx)
        return True

    def child_pixels(
        self,
        index: np.ndarray | None,
        rgba: np.ndarray | None,
        label: str,
        parent: str | None = None,
        *,
        lossless: bool = True,
    ) -> bool:
        """Run the pixel passes on decoded pixels this hunt built (a frame, rebuilt rows)."""
        shared = self.shared
        budget = shared.budget
        arr = index if index is not None else rgba
        if arr is None or arr.size == 0:
            return False
        if self.depth >= budget.max_depth:
            budget.skip(f"pixels of {label}", f"depth cap {budget.max_depth}")
            return False
        digest = hashlib.sha256(np.ascontiguousarray(arr).tobytes()).hexdigest() + f":{arr.shape}"
        if digest in shared.seen_nested:
            return False
        if not budget.take_child():
            budget.skip("nested hunts", f"child cap {budget.max_children}")
            return False
        shared.seen_nested.add(digest)
        ctx = HuntContext(
            data=b"",
            kind="png",
            source=f"{self.source or 'blob'}!{label}",
            dest=None,
            depth=self.depth + 1,
            shared=shared,
            labels=(*self.labels, label),
            parent_id=parent or self.parent_id,
            lossless=lossless,
            pixels_only=True,
        )
        ctx._pixels = (index, rgba)
        ctx._pixels_given = True
        shared.run_child(ctx)
        return True

    # -- pixels -----------------------------------------------------------
    def pixels(self) -> tuple[np.ndarray | None, np.ndarray | None]:
        """(palette index or None, RGBA or None). Decoded once, under the pixel cap."""
        if self._pixels is None:
            from veilscan.hunt.image import load_hunt_image

            index, rgba, notes = load_hunt_image(self.data, self.budget)
            for text in notes:
                self.note(text)
            self._pixels = (index, rgba)
        return self._pixels
