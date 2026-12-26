"""Public Python API."""

from __future__ import annotations

from pathlib import Path

from veilscan.config import VeilConfig
from veilscan.engine import analyze_image, apply_present_policy
from veilscan.image_io import load_rgb, load_rgb_bytes
from veilscan.registry import all_detectors, ensure_loaded
from veilscan.types import EnsembleResult


def analyze(
    image,
    *,
    config: VeilConfig | None = None,
    detectors: list[str] | None = None,
    reference_images=None,
    jpeg_container: bool | None = None,
    source_bytes: bytes | None = None,
) -> EnsembleResult:
    cfg = config or VeilConfig.load()
    return analyze_image(
        image,
        cfg,
        detectors,
        reference_images,
        jpeg_container=jpeg_container,
        source_bytes=source_bytes,
    )


def analyze_path(
    path: str | Path,
    *,
    config: VeilConfig | None = None,
    detectors: list[str] | None = None,
    reference_dir: str | Path | None = None,
    policy: str = "generator",
) -> EnsembleResult:
    data = Path(path).read_bytes()
    from veilscan.decode.container import HUNT_ONLY_KINDS, sniff_kind

    kind = sniff_kind(data)
    from veilscan.hide import probe_hidden

    hidden = probe_hidden(data)
    if kind in HUNT_ONLY_KINDS and not hidden.present:
        raise ValueError(f"{HUNT_ONLY_KINDS[kind]} is a hunt target, not an image scan. Use: veilscan hunt")
    if kind in HUNT_ONLY_KINDS or kind == "unknown":
        if hidden.present:
            from veilscan.types import EnsembleResult

            result = EnsembleResult(
                present=False,
                score=0.0,
                confidence=0.0,
                uncertainty=1.0,
                threshold=1.0,
                explanation="Hidden payload frame found. This file is not an image watermark scan.",
                detectors=[],
                payload=hidden.to_json(),
            )
            return apply_present_policy(result, policy)
    rgb = load_rgb_bytes(data)
    refs = None
    if reference_dir:
        from veilscan.image_io import iter_images

        refs = [load_rgb(p) for p in iter_images(reference_dir)[:32]]
    result = analyze(
        rgb,
        config=config,
        detectors=detectors,
        reference_images=refs,
        source_bytes=data,
    )
    result = apply_present_policy(result, policy)
    from veilscan.locmap import build_location_map

    loc = build_location_map(rgb, watermark=result.heatmap)
    result.location_map = loc.to_json()
    result.payload = hidden.to_json()
    return result


def analyze_images(
    images,
    *,
    config: VeilConfig | None = None,
    detectors: list[str] | None = None,
    reference_images=None,
) -> list[EnsembleResult]:
    """Sequential batch. GPU minibatching is Phase 4 follow-up after checkpoints exist."""
    cfg = config or VeilConfig.load()
    return [analyze_image(im, cfg, detectors, reference_images) for im in images]


def list_detectors() -> list[dict[str, str]]:
    ensure_loaded()
    return [{"name": d.name, "tier": d.tier} for d in all_detectors()]
