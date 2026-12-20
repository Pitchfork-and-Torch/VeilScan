"""Write the keyless-decode constants as JSON, for a second decoder to check itself against.

    py -3 scripts/export_decode_constants.py            # tests/vectors/decode/constants.json
    py -3 scripts/export_decode_constants.py --stdout
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DEST = ROOT / "tests" / "vectors" / "decode" / "constants.json"


def constants() -> dict:
    import veilscan
    from veilscan.decode import container, layouts, score

    return {
        "schema_version": 1,
        "engine_version": veilscan.__version__,
        "accept_score": layouts.ACCEPT_SCORE,
        "max_message_bytes": layouts.MAX_MESSAGE_BYTES,
        "min_framed_chars": layouts.MIN_FRAMED_CHARS,
        "min_unframed_chars": layouts.MIN_UNFRAMED_CHARS,
        "default_layout": layouts.DEFAULT_LAYOUT_ID,
        "layouts": [dict(row) for row in layouts.LSB_LAYOUTS],
        "token_pattern": score._TOKEN_RE.pattern,
        "token_find_pattern": score._TOKEN_FIND.pattern,
        "preferred_keys": sorted(container.PREFERRED_KEYS),
        "skip_keys": sorted(container.SKIP_KEYS),
        "max_text_inflate": container.MAX_TEXT_INFLATE,
        "hunt_only_kinds": sorted(container.HUNT_ONLY_KINDS),
    }


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--dest", type=Path, default=DEST)
    ap.add_argument("--stdout", action="store_true")
    args = ap.parse_args()
    text = json.dumps(constants(), indent=2) + "\n"
    if args.stdout:
        print(text, end="")
        return 0
    args.dest.parent.mkdir(parents=True, exist_ok=True)
    args.dest.write_text(text, encoding="utf-8")
    print(args.dest)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
