"""Finding tiers. A hit is extracted or anomalous content. Info is a standard part of the format.

`HuntResult.status()` counts hits only, so a clean JFIF JPEG or a PDF with an
ordinary Info dictionary reports `empty`. A finding that carries a flag is
always a hit. Info findings stay in the list so nothing is hidden from a reader.
"""

from __future__ import annotations

import re

from veilscan.hunt.types import TIER_HIT, TIER_INFO, HuntFinding

# JPEG APPn payload prefixes written by ordinary encoders and editors.
JPEG_STANDARD_SEGMENTS: tuple[tuple[bytes, str], ...] = (
    (b"JFIF\x00", "JFIF"),
    (b"JFXX\x00", "JFXX"),
    (b"Exif\x00\x00", "Exif"),
    (b"http://ns.adobe.com/xap/1.0/\x00", "XMP"),
    (b"http://ns.adobe.com/xmp/extension/\x00", "XMP extension"),
    (b"ICC_PROFILE\x00", "ICC profile"),
    (b"MPF\x00", "MPF"),
    (b"Photoshop 3.0\x00", "Photoshop IRB"),
    (b"Adobe", "Adobe"),
    (b"Ducky", "Ducky"),
)

# PNG ancillary chunks with a registered meaning that carry no free text.
PNG_STANDARD_CHUNKS = frozenset(
    {
        "acTL",
        "fcTL",
        "fdAT",
        "eXIf",
        "sPLT",
        "hIST",
        "oFFs",
        "pCAL",
        "sCAL",
        "sTER",
        "cICP",
        "mDCV",
        "cLLI",
        "vpAg",
        "caNv",
        "orNT",
        "iDOT",
    }
)

# PNG text keywords that encoders write on their own.
PNG_STANDARD_TEXT_KEYS = frozenset(
    {
        "software",
        "creation time",
        "date:create",
        "date:modify",
        "date:timestamp",
        "xml:com.adobe.xmp",
    }
)

# Comments an editor adds without being asked.
PNG_STOCK_COMMENTS = frozenset({"created with gimp", "created with the gimp"})

# ImageMagick "Raw profile type ..." text: a name line, a byte count, then hex.
RAW_PROFILE = re.compile(r"\s*[A-Za-z0-9 ._-]{1,32}\s+\d{1,10}\s+[0-9A-Fa-f\s]*")

# EXIF tags a camera or encoder fills in. Comment-like tags are not here.
EXIF_STANDARD_TAGS = frozenset(
    {
        "Make",
        "Model",
        "Software",
        "DateTime",
        "DateTimeOriginal",
        "DateTimeDigitized",
        "OffsetTime",
        "OffsetTimeOriginal",
        "OffsetTimeDigitized",
        "SubsecTime",
        "SubsecTimeOriginal",
        "SubsecTimeDigitized",
        "ExifVersion",
        "FlashPixVersion",
        "ComponentsConfiguration",
        "LensMake",
        "LensModel",
        "LensSpecification",
        "BodySerialNumber",
        "LensSerialNumber",
        "HostComputer",
        "GPSVersionID",
        "GPSLatitudeRef",
        "GPSLongitudeRef",
        "GPSAltitudeRef",
        "GPSDateStamp",
        "GPSMapDatum",
        "InteroperabilityIndex",
        "InteroperabilityVersion",
        "SceneType",
        "FileSource",
    }
)

# RIFF LIST/INFO fields written by encoders.
RIFF_STANDARD_INFO = frozenset({"ISFT", "ICRD", "IDPI", "IDIM", "ISRF", "IMED", "ITCH", "IENG"})

# White text is ordinary on a dark header, so it is listed and is a hit only with a flag.
PDF_STANDARD_METHODS = frozenset({"structure", "info", "image", "uri", "white-text"})


def jpeg_segment_label(payload: bytes) -> str | None:
    for prefix, label in JPEG_STANDARD_SEGMENTS:
        if payload.startswith(prefix):
            return label
    return None


def exif_tag_is_standard(name: str, text: str) -> bool:
    if name in EXIF_STANDARD_TAGS:
        return True
    stripped = text.strip()
    if not any(ch.isalnum() for ch in stripped):
        return True  # nothing to read: blank, or a control byte from a binary tag
    try:
        float(stripped)
    except ValueError:
        return False
    return True


def classify(finding: HuntFinding) -> str:
    """Tier for a finding that did not set one."""
    if finding.flag_hit:
        return TIER_HIT
    if (finding.extra or {}).get("standard"):
        return TIER_INFO
    family, method = finding.family, finding.method
    if family == "pdf" and method in PDF_STANDARD_METHODS:
        return TIER_INFO
    if family == "audio" and method.startswith("info:") and method[5:] in RIFF_STANDARD_INFO:
        return TIER_INFO
    if family == "archive":
        return TIER_INFO
    if family == "qr" and method == "visible" and finding.depth == 0:
        return TIER_INFO
    return TIER_HIT
