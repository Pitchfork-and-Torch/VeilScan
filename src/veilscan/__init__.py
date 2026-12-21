"""VeilScan: watermark presence, keyless decode, and forensic hunt extract."""

from veilscan.api import analyze, analyze_images, analyze_path, list_detectors
from veilscan.decode import decode_bytes, decode_path
from veilscan.hide import extract_hidden, hide_bytes, hide_path
from veilscan.hunt import hunt_bytes, hunt_path
from veilscan.locate import (
    build_location_map,
    render_location_chart,
    render_location_overlay,
    save_location_chart,
    save_location_overlay,
)
from veilscan.types import DetectionResult, EnsembleResult

__version__ = "3.0.0"
__all__ = [
    "analyze",
    "analyze_images",
    "analyze_path",
    "build_location_map",
    "decode_bytes",
    "decode_path",
    "extract_hidden",
    "hide_bytes",
    "hide_path",
    "hunt_bytes",
    "hunt_path",
    "list_detectors",
    "render_location_chart",
    "render_location_overlay",
    "save_location_chart",
    "save_location_overlay",
    "DetectionResult",
    "EnsembleResult",
    "__version__",
]
