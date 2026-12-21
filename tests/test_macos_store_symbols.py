from __future__ import annotations

import struct
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "macos" / "scripts"))

from prepare_runtime import strip_tk
from scan_store_symbols import REJECTED_SYMBOLS, scan_tree, undefined_symbols


def _macho_with_undefined(symbol: str) -> bytes:
    name = symbol.encode("ascii") + b"\x00"
    header_size = 32
    cmdsize = 24
    symoff = header_size + cmdsize
    stroff = symoff + 16
    header = struct.pack(
        "<IiiIIIII",
        0xFEEDFACF,
        0x0100000C,
        0,
        2,
        1,
        cmdsize,
        0,
        0,
    )
    symtab = struct.pack("<IIIIII", 0x2, cmdsize, symoff, 1, stroff, len(name))
    nlist = struct.pack("<IBBHQ", 0, 0x01, 0, 0, 0)
    return header + symtab + nlist + name


def test_rejected_symbol_list_matches_review_notice() -> None:
    assert "_NSWindowDidOrderOnScreenNotification" in REJECTED_SYMBOLS
    assert "_dgemm" in REJECTED_SYMBOLS
    assert "_lsame_" in REJECTED_SYMBOLS
    assert "_xerbla_array__" in REJECTED_SYMBOLS
    assert len(REJECTED_SYMBOLS) == 44


def test_scanner_reads_undefined_symbol(tmp_path: Path) -> None:
    binary = tmp_path / "libtk.dylib"
    binary.write_bytes(_macho_with_undefined("_NSWindowDidOrderOnScreenNotification"))
    assert "_NSWindowDidOrderOnScreenNotification" in undefined_symbols(str(binary))
    hits = scan_tree(str(tmp_path))
    assert hits == [(str(binary), ["_NSWindowDidOrderOnScreenNotification"])]


def test_scanner_ignores_public_cblas_name(tmp_path: Path) -> None:
    binary = tmp_path / "mod.so"
    binary.write_bytes(_macho_with_undefined("_cblas_dgemm$NEWLAPACK$ILP64"))
    assert scan_tree(str(tmp_path)) == []


def test_strip_tk_removes_tcl_and_tkinter(tmp_path: Path) -> None:
    root = tmp_path / "python"
    (root / "lib" / "tk9.0").mkdir(parents=True)
    (root / "lib" / "tk9.0" / "tk.tcl").write_text("tk\n", encoding="utf-8")
    (root / "lib" / "libtcl9tk9.0.dylib").write_bytes(b"tk")
    (root / "lib" / "python3.12" / "tkinter").mkdir(parents=True)
    (root / "lib" / "python3.12" / "tkinter" / "__init__.py").write_text("", encoding="utf-8")
    (root / "lib" / "python3.12" / "lib-dynload").mkdir(parents=True)
    (root / "lib" / "python3.12" / "lib-dynload" / "_tkinter.cpython-312-darwin.so").write_bytes(b"x")
    (root / "lib" / "python3.12" / "json").mkdir(parents=True)
    (root / "lib" / "python3.12" / "json" / "__init__.py").write_text("", encoding="utf-8")
    (root / "lib" / "python3.12" / "threading.py").write_text("", encoding="utf-8")
    removed = strip_tk(root)
    assert removed
    assert not (root / "lib" / "libtcl9tk9.0.dylib").exists()
    assert not (root / "lib" / "tk9.0").exists()
    assert not (root / "lib" / "python3.12" / "tkinter").exists()
    assert not (root / "lib" / "python3.12" / "lib-dynload" / "_tkinter.cpython-312-darwin.so").exists()
    assert (root / "lib" / "python3.12" / "json" / "__init__.py").is_file()
    assert (root / "lib" / "python3.12" / "threading.py").is_file()
