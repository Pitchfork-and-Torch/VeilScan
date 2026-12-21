#!/usr/bin/env python3
"""Fail when an app bundle imports a symbol App Review has rejected.

The names are the ones Apple lists for Guideline 2.5.1. Each Mach-O file is
read directly, so the check runs on Linux as well as on macOS.
"""

from __future__ import annotations

import os
import struct
import sys

REJECTED_SYMBOLS = frozenset(
    {
        "_NSWindowDidOrderOnScreenNotification",
        "_caxpy",
        "_ccopy",
        "_cgemm",
        "_cgemv",
        "_cswap",
        "_ctrsm",
        "_ctrsv",
        "_dasum",
        "_daxpy",
        "_dcabs1_",
        "_dcopy",
        "_dgemm",
        "_dgemv",
        "_dnrm2",
        "_dswap",
        "_dtrsm",
        "_dtrsv",
        "_dzasum",
        "_dznrm2",
        "_icamax",
        "_idamax",
        "_isamax",
        "_izamax",
        "_lsame_",
        "_sasum",
        "_saxpy",
        "_scasum",
        "_scnrm2",
        "_scopy",
        "_sgemm",
        "_sgemv",
        "_snrm2",
        "_sswap",
        "_strsm",
        "_strsv",
        "_xerbla_array__",
        "_zaxpy",
        "_zcopy",
        "_zgemm",
        "_zgemv",
        "_zswap",
        "_ztrsm",
        "_ztrsv",
    }
)

LC_SYMTAB = 0x2
N_UNDF = 0x0
N_TYPE = 0x0E
N_EXT = 0x01

THIN_MAGICS = {
    b"\xfe\xed\xfa\xce": (">", False),
    b"\xce\xfa\xed\xfe": ("<", False),
    b"\xfe\xed\xfa\xcf": (">", True),
    b"\xcf\xfa\xed\xfe": ("<", True),
}
FAT_MAGICS = {b"\xca\xfe\xba\xbe": 20, b"\xca\xfe\xba\xbf": 32}
MAX_FAT_SLICES = 30


def _undefined_symbols(blob: bytes) -> list[str]:
    if len(blob) < 28:
        return []
    parsed = THIN_MAGICS.get(blob[:4])
    if parsed is None:
        return []
    endian, is64 = parsed
    header = 32 if is64 else 28
    ncmds = struct.unpack(endian + "I", blob[16:20])[0]
    offset = header
    names: list[str] = []
    nlist = 16 if is64 else 12
    for _ in range(ncmds):
        if offset + 8 > len(blob):
            break
        cmd, cmdsize = struct.unpack(endian + "II", blob[offset : offset + 8])
        if cmdsize < 8:
            break
        if cmd == LC_SYMTAB and offset + 24 <= len(blob):
            symoff, nsyms, stroff, strsize = struct.unpack(
                endian + "IIII", blob[offset + 8 : offset + 24]
            )
            strtab = blob[stroff : stroff + strsize]
            for index in range(nsyms):
                entry = symoff + index * nlist
                if entry + nlist > len(blob):
                    break
                if is64:
                    strx, ntype, _nsect, _ndesc, _value = struct.unpack(
                        endian + "IBBHQ", blob[entry : entry + 16]
                    )
                else:
                    strx, ntype, _nsect, _ndesc, _value = struct.unpack(
                        endian + "IBBHI", blob[entry : entry + 12]
                    )
                if (ntype & N_TYPE) == N_UNDF and (ntype & N_EXT):
                    end = strtab.find(b"\x00", strx)
                    if end < 0:
                        continue
                    names.append(strtab[strx:end].decode("ascii", "replace"))
        offset += cmdsize
    return names


def macho_slices(data: bytes) -> list[bytes]:
    if len(data) < 8:
        return []
    if data[:4] in THIN_MAGICS:
        return [data]
    entry_size = FAT_MAGICS.get(data[:4])
    if entry_size is None:
        return []
    count = struct.unpack(">I", data[4:8])[0]
    if count == 0 or count > MAX_FAT_SLICES:
        return []
    slices: list[bytes] = []
    cursor = 8
    for _ in range(count):
        entry = data[cursor : cursor + entry_size]
        if len(entry) < entry_size:
            return []
        if entry_size == 20:
            offset = struct.unpack(">I", entry[8:12])[0]
            size = struct.unpack(">I", entry[12:16])[0]
        else:
            offset = struct.unpack(">Q", entry[8:16])[0]
            size = struct.unpack(">Q", entry[16:24])[0]
        slices.append(data[offset : offset + size])
        cursor += entry_size
    return slices


def undefined_symbols(path: str) -> set[str]:
    try:
        with open(path, "rb") as handle:
            data = handle.read()
    except OSError:
        return set()
    names: set[str] = set()
    for blob in macho_slices(data):
        names.update(_undefined_symbols(blob))
    return names


def is_macho(path: str) -> bool:
    try:
        with open(path, "rb") as handle:
            magic = handle.read(4)
    except OSError:
        return False
    return magic in THIN_MAGICS or magic in FAT_MAGICS


def scan_tree(root: str) -> list[tuple[str, list[str]]]:
    hits: list[tuple[str, list[str]]] = []
    for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
        dirnames[:] = [name for name in dirnames if not os.path.islink(os.path.join(dirpath, name))]
        for name in filenames:
            path = os.path.join(dirpath, name)
            if os.path.islink(path) or not os.path.isfile(path):
                continue
            if not is_macho(path):
                continue
            found = sorted(undefined_symbols(path) & REJECTED_SYMBOLS)
            if found:
                hits.append((path, found))
    hits.sort(key=lambda item: item[0])
    return hits


def main(argv: list[str]) -> int:
    if len(argv) != 2:
        print("usage: scan_store_symbols.py PATH", file=sys.stderr)
        return 2
    root = argv[1]
    if not os.path.exists(root):
        print(f"{root} does not exist", file=sys.stderr)
        return 1
    hits = scan_tree(root)
    if not hits:
        print(f"no rejected App Store symbols in {root}")
        return 0
    print(f"rejected App Store symbols in {root}:", file=sys.stderr)
    for path, symbols in hits:
        print(path, file=sys.stderr)
        for symbol in symbols:
            print(f"  {symbol}", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
