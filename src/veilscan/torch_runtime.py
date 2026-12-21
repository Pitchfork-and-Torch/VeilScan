"""Import PyTorch, and turn oneDNN off when this process cannot map a JIT page.

oneDNN writes machine code through Xbyak. On Apple silicon the allocator calls
mmap with MAP_JIT. The hardened runtime rejects that call unless the process
has com.apple.security.cs.allow-jit, and that entitlement allows one JIT region
for the whole process. oneDNN asks for a region per kernel, so the entitlement
does not cover a scan, and this app does not request it. When the trial map
fails, oneDNN is turned off and PyTorch uses its other kernels.

The message "bad err=8 in Xbyak::Error" is Xbyak_aarch64's failed allocation
(the string table entry "can't alloc"), which is this mmap returning failure.

https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.security.cs.allow-jit
https://developer.apple.com/documentation/apple-silicon/porting-just-in-time-compilers-to-apple-silicon
https://uxlfoundation.github.io/oneDNN/dev_guide_link.html
https://github.com/fujitsu/xbyak_aarch64/blob/master/src/err_impl.h
"""

from __future__ import annotations

import sys

_MAP_FAILED = (1 << 64) - 1


def _mapped(ptr: int | None) -> bool:
    if ptr is None or ptr == 0 or ptr == -1 or ptr == _MAP_FAILED:
        return False
    return True


def _darwin_map_jit_allowed() -> bool:
    import ctypes

    libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
    getpagesize = libc.getpagesize
    getpagesize.restype = ctypes.c_int
    page = max(int(getpagesize()), 4096)
    mmap = libc.mmap
    mmap.restype = ctypes.c_void_p
    mmap.argtypes = [
        ctypes.c_void_p,
        ctypes.c_size_t,
        ctypes.c_int,
        ctypes.c_int,
        ctypes.c_int,
        ctypes.c_int64,
    ]
    prot_read_write = 0x01 | 0x02
    map_private_anon_jit = 0x0002 | 0x1000 | 0x0800
    ptr = mmap(None, page, prot_read_write, map_private_anon_jit, -1, 0)
    if not _mapped(ptr):
        return False
    munmap = libc.munmap
    munmap.restype = ctypes.c_int
    munmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t]
    if munmap(ptr, page) != 0:
        return False
    return True


def _jit_pages_allowed() -> bool:
    if sys.platform != "darwin":
        return True
    try:
        return _darwin_map_jit_allowed()
    except Exception:
        return False


def _disable_onednn_jit(torch_mod: object) -> None:
    backends = getattr(torch_mod, "backends", None)
    mkldnn = getattr(backends, "mkldnn", None)
    if mkldnn is None:
        return
    try:
        if not mkldnn.is_available():
            return
    except Exception:
        return
    try:
        mkldnn.enabled = False
        return
    except Exception:
        pass
    setter = getattr(getattr(torch_mod, "_C", None), "_set_mkldnn_enabled", None)
    if setter is not None:
        setter(False)


def import_torch():
    """Import torch, after turning oneDNN off when JIT pages are refused."""
    import torch

    if not _jit_pages_allowed():
        _disable_onednn_jit(torch)
    return torch
