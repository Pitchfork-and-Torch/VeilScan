#!/bin/bash
# Build macos/dist/VeilScan.app from scratch: release binary, icon, and a
# relocatable CPython plus the installed packages. Configs and checkpoints sit
# beside site-packages because VeilScan resolves them from the package file path.
# The result is signed for this Mac only. macos/package_mas.sh signs a copy for
# the Mac App Store.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MACOS="$ROOT/macos"
DIST="$MACOS/dist"
APP="$DIST/VeilScan.app"
VENV_PY="$ROOT/.venv/bin/python"

if [[ ! -x "$VENV_PY" ]]; then
  echo "Missing $VENV_PY. Install VeilScan into .venv first." >&2
  exit 1
fi

PY_BIN="$("$VENV_PY" -c 'import os, sys; print(os.path.realpath(sys.executable))')"
PY_ROOT="$(cd "$(dirname "$(dirname "$PY_BIN")")" && pwd)"
echo "Swift release build"
swift build -c release --package-path "$MACOS" --arch arm64
BIN_DIR="$(swift build -c release --package-path "$MACOS" --arch arm64 --show-bin-path)"
if [[ ! -x "$BIN_DIR/VeilScan" ]]; then
  echo "Swift binary not found in $BIN_DIR" >&2
  exit 1
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/VeilScan" "$APP/Contents/MacOS/VeilScan"
chmod 755 "$APP/Contents/MacOS/VeilScan"
cp "$MACOS/Info.plist" "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"

ICONSET="$MACOS/.build/AppIcon.iconset"
rm -rf "$ICONSET"
"$VENV_PY" "$MACOS/scripts/make_icon.py" "$ICONSET"
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

echo "Copying Python from $PY_ROOT"
mkdir -p "$APP/Contents/Resources/python"
rsync -a "$PY_ROOT/" "$APP/Contents/Resources/python/"

SITE="$APP/Contents/Resources/python/lib/python3.12/site-packages"
mkdir -p "$SITE"
rsync -a \
  --exclude '__pycache__/' \
  --exclude '*.pyc' \
  --exclude '__editable__.veilscan*' \
  --exclude 'veilscan-*.dist-info/' \
  --exclude '_pytest/' \
  --exclude 'pytest/' \
  --exclude 'pytest-*.dist-info/' \
  --exclude 'tests/' \
  --exclude 'torch/' \
  --exclude 'torch-*.dist-info/' \
  --exclude 'functorch/' \
  --exclude 'torchgen/' \
  --exclude 'torchvision/' \
  --exclude 'torchvision-*.dist-info/' \
  "$ROOT/.venv/lib/python3.12/site-packages/" "$SITE/"
rsync -a \
  --exclude '__pycache__/' \
  --exclude '*.pyc' \
  "$ROOT/src/veilscan/" "$SITE/veilscan/"

PYLIB="$APP/Contents/Resources/python/lib/python3.12"
mkdir -p "$PYLIB/configs" "$PYLIB/checkpoints"
rsync -a "$ROOT/configs/" "$PYLIB/configs/"
cp "$ROOT/checkpoints/residual_cnn.npz" "$ROOT/checkpoints/fsnet_lite.npz" "$ROOT/checkpoints/manifest.json" "$PYLIB/checkpoints/"
if [[ -e "$SITE/torch" || -e "$SITE/torch-"*.dist-info ]]; then
  echo "The bundled runtime still contains PyTorch." >&2
  exit 1
fi

echo "Preparing the bundled runtime for App Store symbol rules"
"$VENV_PY" "$MACOS/scripts/prepare_runtime.py" \
  "$APP/Contents/Resources/python" \
  "$MACOS/.cache/wheels"

if [[ -f "$APP/Contents/Resources/python/lib/libpython3.12.dylib" ]]; then
  install_name_tool -id "@loader_path/libpython3.12.dylib" \
    "$APP/Contents/Resources/python/lib/libpython3.12.dylib"
fi
chmod 755 "$APP/Contents/Resources/python/bin/python3.12"

echo "Checking the bundled runtime"
SMOKE_HOME="$(mktemp -d /tmp/veilscan-smoke.XXXX)"
(
  cd "$SMOKE_HOME"
  env -i \
    PATH="/usr/bin:/bin" \
    HOME="$SMOKE_HOME" \
    TMPDIR="$SMOKE_HOME" \
    VEIL_PREFIX="$APP/Contents/Resources/python" \
    MPLBACKEND="Agg" \
    "$APP/Contents/Resources/python/bin/python3.12" -I -B - <<'PY'
import os
import sys
from pathlib import Path

prefix = Path(sys.prefix).resolve()
expected = Path(os.environ["VEIL_PREFIX"]).resolve()
if prefix != expected:
    raise SystemExit(f"prefix {prefix} is not {expected}")
import veilscan
from veilscan.config import _pkg_default_path
from veilscan.detectors.deep import _checkpoint_dir
from veilscan.hunt.budget import config_path

cfg = _pkg_default_path()
if not cfg.is_file():
    raise SystemExit(f"missing config {cfg}")
hunt_cfg = config_path()
if not hunt_cfg.is_file():
    raise SystemExit(f"missing hunt config {hunt_cfg}")
ck = _checkpoint_dir(None)
for name in ("residual_cnn.npz", "fsnet_lite.npz"):
    if not (ck / name).is_file():
        raise SystemExit(f"missing checkpoint {ck / name}")
import numpy  # noqa: F401
import cv2  # noqa: F401
import PIL  # noqa: F401
import yaml  # noqa: F401
import scipy
try:
    import torch  # noqa: F401
except ImportError:
    pass
else:
    raise SystemExit("PyTorch is present in the bundled runtime")
from veilscan.api import analyze
from veilscan.detectors.deep import native_windows
rgb = numpy.zeros((128, 128, 3), dtype=numpy.uint8)
report = analyze(rgb, detectors=["residual_cnn", "fsnet_lite"])
if any(row.skipped for row in report.detectors):
    raise SystemExit("deep detectors skipped in the bundled runtime")
if "torch" in sys.modules:
    raise SystemExit("scan imported torch")
if len(native_windows(rgb)) != 1:
    raise SystemExit("native window helper failed")
from scipy.linalg import inv
if inv([[1.0, 0.0], [0.0, 1.0]]).shape != (2, 2):
    raise SystemExit("scipy.linalg.inv failed")
print("smoke-ok", veilscan.__file__, "scipy", scipy.__version__)
PY
)
rm -rf "$SMOKE_HOME"

echo "Checking App Store symbols"
"$VENV_PY" "$MACOS/scripts/scan_store_symbols.py" "$APP"

echo "Stripping metadata and signing for local use"
xattr -cr "$APP"
# Inside out: the interpreter first, then the app. Both are signed with the
# App Sandbox entitlements, so this build has no network access either. The
# smoke check above has to run before this point, because the signed
# interpreter only starts when the sandboxed app launches it.
codesign --force --sign - \
  --entitlements "$MACOS/VeilScanHelper.entitlements" \
  "$APP/Contents/Resources/python/bin/python3.12"
codesign --force --sign - \
  --entitlements "$MACOS/VeilScan.entitlements" \
  "$APP"
codesign --verify --verbose=2 "$APP"
echo "Built $APP"
du -sh "$APP"
