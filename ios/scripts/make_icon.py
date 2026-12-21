"""Draw the iOS app icon: the VeilScan mark from the Mac icon on a full square.

    python ios/scripts/make_icon.py

iOS wants one opaque 1024 x 1024 image and rounds the corners itself, so the
slate fills the whole square and the mark keeps the Mac icon's proportions.
"""

from __future__ import annotations

import importlib.util
import sys
from pathlib import Path

from PIL import Image

ROOT = Path(__file__).resolve().parents[2]
SLATE = (23, 33, 40)
SIZE = 1024


def mac_icon():
    path = ROOT / "macos" / "scripts" / "make_icon.py"
    spec = importlib.util.spec_from_file_location("veilscan_mac_icon", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def render(size: int = SIZE) -> Image.Image:
    square = Image.new("RGBA", (size, size), SLATE + (255,))
    square.alpha_composite(mac_icon().render(size))
    return square.convert("RGB")


def main() -> None:
    default = ROOT / "ios" / "VeilScan" / "Assets.xcassets" / "AppIcon.appiconset" / "AppIcon-1024.png"
    dest = Path(sys.argv[1]) if len(sys.argv) > 1 else default
    dest.parent.mkdir(parents=True, exist_ok=True)
    render().save(dest, optimize=True)
    print("wrote", dest)


if __name__ == "__main__":
    main()
