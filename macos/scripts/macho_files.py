#!/usr/bin/env python3
"""List the code inside an app bundle that has to be signed, deepest path first.

Each output line is "kind<TAB>path". The kind is read from the Mach-O header,
not from the file name:

    executable   a program that can be started as a process
    library      a dynamic library or a loadable module (.dylib, .so, and so on)
    framework    a .framework folder, listed after the files inside it
    bundle       any other nested code bundle (.app, .xpc, .appex)

The app's own main executable is left out. It is signed with the app itself.
Symbolic links are skipped, because the file they point to is listed once.
"""

from __future__ import annotations

import os
import struct
import sys

MH_EXECUTE = 0x2
MH_DYLIB = 0x6
MH_BUNDLE = 0x8

THIN_MAGICS = {
    b"\xfe\xed\xfa\xce": ">",  # 32-bit, big endian
    b"\xce\xfa\xed\xfe": "<",  # 32-bit, little endian
    b"\xfe\xed\xfa\xcf": ">",  # 64-bit, big endian
    b"\xcf\xfa\xed\xfe": "<",  # 64-bit, little endian
}
FAT_MAGICS = {b"\xca\xfe\xba\xbe": 20, b"\xca\xfe\xba\xbf": 32}  # entry size per slice
# A Java class file starts with the same four bytes as a universal binary. Its
# next field is a version number of 45 or more, where a universal binary holds a
# small slice count.
MAX_FAT_SLICES = 30

NESTED_BUNDLE_SUFFIXES = (".app", ".xpc", ".appex")


def _thin_filetype(header: bytes) -> int | None:
    order = THIN_MAGICS.get(header[:4])
    if order is None or len(header) < 16:
        return None
    return struct.unpack(order + "I", header[12:16])[0]


def macho_filetype(path: str) -> int | None:
    """Return the Mach-O file type, or None when the file is not Mach-O."""
    try:
        with open(path, "rb") as handle:
            header = handle.read(16)
            if len(header) < 8:
                return None
            if header[:4] in THIN_MAGICS:
                return _thin_filetype(header)
            entry_size = FAT_MAGICS.get(header[:4])
            if entry_size is None:
                return None
            count = struct.unpack(">I", header[4:8])[0]
            if count == 0 or count > MAX_FAT_SLICES:
                return None
            handle.seek(8)
            entry = handle.read(entry_size)
            if len(entry) < entry_size:
                return None
            if entry_size == 20:
                offset = struct.unpack(">I", entry[8:12])[0]
            else:
                offset = struct.unpack(">Q", entry[8:16])[0]
            handle.seek(offset)
            return _thin_filetype(handle.read(16))
    except OSError:
        return None


def classify(path: str) -> str | None:
    filetype = macho_filetype(path)
    if filetype == MH_EXECUTE:
        return "executable"
    if filetype in (MH_DYLIB, MH_BUNDLE):
        return "library"
    return None


def main_executable(app: str) -> str | None:
    """Path of the app's main executable, read from Contents/MacOS."""
    import plistlib

    try:
        with open(os.path.join(app, "Contents", "Info.plist"), "rb") as handle:
            name = plistlib.load(handle).get("CFBundleExecutable")
    except (OSError, ValueError):
        return None
    if not name:
        return None
    return os.path.join(app, "Contents", "MacOS", name)


def walk(app: str) -> list[tuple[str, str]]:
    app = os.path.normpath(app)
    skip = main_executable(app)
    files: list[tuple[str, str]] = []
    bundles: list[tuple[str, str]] = []
    for root, dirs, names in os.walk(app, followlinks=False):
        for name in dirs:
            full = os.path.join(root, name)
            if os.path.islink(full):
                continue
            if name.endswith(".framework"):
                bundles.append(("framework", full))
            elif name.endswith(NESTED_BUNDLE_SUFFIXES):
                bundles.append(("bundle", full))
        for name in names:
            full = os.path.join(root, name)
            if os.path.islink(full) or not os.path.isfile(full):
                continue
            if skip and os.path.normpath(full) == os.path.normpath(skip):
                continue
            kind = classify(full)
            if kind:
                files.append((kind, full))

    def depth(item: tuple[str, str]) -> tuple[int, str]:
        return (-item[1].count(os.sep), item[1])

    # Libraries, then executables, then the folders that contain them.
    order = {"library": 0, "executable": 1}
    files.sort(key=lambda item: (order[item[0]],) + depth(item))
    bundles.sort(key=depth)
    return files + bundles


def main(argv: list[str]) -> int:
    if len(argv) != 2:
        print("usage: macho_files.py PATH_TO_APP", file=sys.stderr)
        return 2
    app = argv[1]
    if not os.path.isdir(os.path.join(app, "Contents")):
        print(f"{app} is not an app bundle", file=sys.stderr)
        return 1
    for kind, path in walk(app):
        print(f"{kind}\t{path}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
