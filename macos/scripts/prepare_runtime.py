#!/usr/bin/env python3
"""Prepare the Python copied into VeilScan.app for the Mac App Store.

https://github.com/python/cpython/issues/129247
https://github.com/scipy/scipy/issues/20893
"""

from __future__ import annotations

import hashlib
import json
import os
import shutil
import sys
import urllib.request
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from scan_store_symbols import REJECTED_SYMBOLS, scan_tree, undefined_symbols

TK_DIR_NAMES = {
    "tkinter",
    "idlelib",
    "turtledemo",
}
TK_FILE_NAMES = {"turtle.py"}


def _is_tk_dir(name: str) -> bool:
    lowered = name.lower()
    if name in TK_DIR_NAMES:
        return True
    if lowered.startswith(("tcl", "tk", "itcl")):
        return True
    return lowered.startswith("thread") and lowered[6:7].isdigit()


def _is_tk_file(name: str) -> bool:
    lowered = name.lower()
    if name in TK_FILE_NAMES or name.startswith("_tkinter"):
        return True
    return lowered.startswith(("libtcl", "libtk"))


def strip_tk(python_root: Path) -> list[str]:
    removed: list[str] = []
    for dirpath, dirnames, filenames in os.walk(python_root, topdown=True, followlinks=False):
        keep_dirs: list[str] = []
        for name in dirnames:
            path = Path(dirpath) / name
            if path.is_symlink():
                keep_dirs.append(name)
                continue
            if _is_tk_dir(name):
                shutil.rmtree(path)
                removed.append(str(path.relative_to(python_root)))
            else:
                keep_dirs.append(name)
        dirnames[:] = keep_dirs
        for name in filenames:
            path = Path(dirpath) / name
            if path.is_symlink():
                continue
            if _is_tk_file(name):
                path.unlink()
                removed.append(str(path.relative_to(python_root)))
    return removed


def site_packages(python_root: Path) -> Path:
    lib = python_root / "lib"
    matches = sorted(lib.glob("python3.*/site-packages"))
    if not matches:
        raise SystemExit(f"no site-packages under {lib}")
    return matches[-1]


def scipy_imports_rejected(site: Path) -> bool:
    scipy_root = site / "scipy"
    if not scipy_root.is_dir():
        return False
    for path in scipy_root.rglob("*"):
        if path.is_symlink() or not path.is_file():
            continue
        if path.suffix not in {".so", ".dylib"}:
            continue
        if undefined_symbols(str(path)) & REJECTED_SYMBOLS:
            return True
    return False


def installed_scipy_version(site: Path) -> str:
    versions = []
    for info in site.glob("scipy-*.dist-info"):
        name = info.name
        if name.startswith("scipy-") and name.endswith(".dist-info"):
            versions.append(name[len("scipy-") : -len(".dist-info")])
    if len(versions) != 1:
        raise SystemExit(f"expected one SciPy install in {site}, found {versions or 'none'}")
    return versions[0]


def _download(url: str, dest: Path) -> None:
    dest.parent.mkdir(parents=True, exist_ok=True)
    tmp = dest.with_suffix(dest.suffix + ".tmp")
    with urllib.request.urlopen(url) as response, open(tmp, "wb") as handle:
        shutil.copyfileobj(response, handle)
    tmp.replace(dest)


def openblas_wheel(version: str, cache: Path) -> Path:
    meta_url = f"https://pypi.org/pypi/scipy/{version}/json"
    with urllib.request.urlopen(meta_url) as response:
        payload = json.load(response)
    chosen = None
    for item in payload.get("urls", []):
        filename = item.get("filename", "")
        if filename.endswith("cp312-cp312-macosx_12_0_arm64.whl"):
            chosen = item
            break
    if chosen is None:
        raise SystemExit(
            f"SciPy {version} has no cp312 macosx_12_0_arm64 wheel. "
            "That wheel bundles OpenBLAS and is the Mac App Store build."
        )
    filename = chosen["filename"]
    digest = chosen.get("digests", {}).get("sha256")
    dest = cache / filename
    if not dest.is_file() or (digest and hashlib.sha256(dest.read_bytes()).hexdigest() != digest):
        _download(chosen["url"], dest)
    if digest and hashlib.sha256(dest.read_bytes()).hexdigest() != digest:
        raise SystemExit(f"SHA-256 mismatch for {filename}")
    return dest


def replace_scipy(site: Path, wheel: Path) -> None:
    for path in list(site.glob("scipy")) + list(site.glob("scipy-*.dist-info")) + list(site.glob("scipy.libs")):
        if path.is_dir():
            shutil.rmtree(path)
        elif path.exists():
            path.unlink()
    with zipfile.ZipFile(wheel) as archive:
        archive.extractall(site)


def prepare(python_root: Path, cache: Path) -> None:
    removed = strip_tk(python_root)
    print(f"removed {len(removed)} Tcl/Tk paths")
    site = site_packages(python_root)
    if scipy_imports_rejected(site):
        version = installed_scipy_version(site)
        wheel = openblas_wheel(version, cache)
        replace_scipy(site, wheel)
        print(f"replaced SciPy {version} with {wheel.name}")
        if scipy_imports_rejected(site):
            raise SystemExit("SciPy still imports a rejected App Store symbol after the OpenBLAS wheel swap")
    else:
        print("SciPy does not import a rejected App Store symbol")
    hits = scan_tree(str(python_root))
    if hits:
        for path, symbols in hits:
            print(path, file=sys.stderr)
            for symbol in symbols:
                print(f"  {symbol}", file=sys.stderr)
        raise SystemExit("the prepared Python still imports a rejected App Store symbol")


def main(argv: list[str]) -> int:
    if len(argv) not in (2, 3):
        print("usage: prepare_runtime.py PYTHON_ROOT [CACHE_DIR]", file=sys.stderr)
        return 2
    python_root = Path(argv[1]).resolve()
    if not python_root.is_dir():
        print(f"{python_root} is not a directory", file=sys.stderr)
        return 1
    cache = Path(argv[2]).resolve() if len(argv) == 3 else python_root.parent / "wheel-cache"
    prepare(python_root, cache)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
