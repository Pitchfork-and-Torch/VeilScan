"""Draw a simple VeilScan icon and write an iconset directory."""

from __future__ import annotations

import sys
from pathlib import Path

from PIL import Image, ImageDraw


def render(size: int) -> Image.Image:
    image = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    draw = ImageDraw.Draw(image)
    margin = max(1, round(size * 0.07))
    radius = max(2, round(size * 0.23))
    draw.rounded_rectangle(
        [margin, margin, size - margin - 1, size - margin - 1],
        radius=radius,
        fill=(23, 33, 40, 255),
    )

    cx = cy = size / 2
    radius_mark = size * 0.26
    box = [cx - radius_mark, cy - radius_mark, cx + radius_mark, cy + radius_mark]

    veil = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    veil_draw = ImageDraw.Draw(veil)
    band = max(1, round(size * 0.11))
    veil_draw.polygon(
        [
            (cx - radius_mark * 1.15, cy - band * 0.15),
            (cx + radius_mark * 1.15, cy - radius_mark * 0.55),
            (cx + radius_mark * 1.15, cy - radius_mark * 0.55 + band),
            (cx - radius_mark * 1.15, cy - band * 0.15 + band),
        ],
        fill=(143, 211, 214, 220),
    )
    mask = Image.new("L", (size, size), 0)
    ImageDraw.Draw(mask).ellipse(box, fill=255)
    veil.putalpha(Image.frombytes("L", (size, size), bytes(a & m for a, m in zip(veil.getchannel("A").tobytes(), mask.tobytes()))))
    image.alpha_composite(veil)

    stroke = max(1, round(size * 0.04))
    ImageDraw.Draw(image).ellipse(box, outline=(143, 211, 214, 255), width=stroke)
    scan_y = cy + radius_mark * 0.22
    scan_w = max(1, round(size * 0.02))
    ImageDraw.Draw(image).line(
        [(cx - radius_mark * 0.62, scan_y), (cx + radius_mark * 0.62, scan_y)],
        fill=(244, 247, 246, 235),
        width=scan_w,
    )
    return image


def main() -> None:
    if len(sys.argv) != 2:
        raise SystemExit("usage: make_icon.py AppIcon.iconset")
    iconset = Path(sys.argv[1])
    iconset.mkdir(parents=True, exist_ok=True)
    sizes = {
        "icon_16x16.png": 16,
        "icon_16x16@2x.png": 32,
        "icon_32x32.png": 32,
        "icon_32x32@2x.png": 64,
        "icon_128x128.png": 128,
        "icon_128x128@2x.png": 256,
        "icon_256x256.png": 256,
        "icon_256x256@2x.png": 512,
        "icon_512x512.png": 512,
        "icon_512x512@2x.png": 1024,
    }
    for name, size in sizes.items():
        render(size).save(iconset / name)


if __name__ == "__main__":
    main()
