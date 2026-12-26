from __future__ import annotations

import hashlib
import struct
from dataclasses import dataclass

from veilscan.hide.crypto import (
    KDF_ITERS,
    MAC_LEN,
    NONCE_LEN,
    SALT_LEN,
    derive_keys,
    mac_ok,
    mac_tag,
    new_nonce,
    new_salt,
    xor_stream,
)

MAGIC = b"VS31HIDE"
VERSION = 1
FLAG_ENCRYPTED = 1
MAX_PAYLOAD = 1 << 20
CHECK_LEN = 32


@dataclass(frozen=True)
class HideFrame:
    payload: bytes
    encrypted: bool
    text: str | None
    raw: bytes


def _header(flags: int, salt: bytes, nonce: bytes, iters: int, length: int) -> bytes:
    return MAGIC + struct.pack(">BB", VERSION, flags) + salt + nonce + struct.pack(">II", int(iters), int(length))


def pack_frame(message: str, passphrase: str | None = None) -> bytes:
    plain = message.encode("utf-8")
    if not plain:
        raise ValueError("message is empty")
    if len(plain) > MAX_PAYLOAD:
        raise ValueError("message is too large")
    encrypted = bool(passphrase)
    flags = FLAG_ENCRYPTED if encrypted else 0
    if encrypted:
        salt = new_salt()
        nonce = new_nonce()
        iters = KDF_ITERS
        stream_key, mac_key = derive_keys(passphrase or "", salt, iters)
        body = xor_stream(plain, stream_key, nonce)
        head = _header(flags, salt, nonce, iters, len(body))
        tag = mac_tag(mac_key, head + body)
        return head + body + tag
    salt = b"\x00" * SALT_LEN
    nonce = b"\x00" * NONCE_LEN
    iters = 0
    head = _header(flags, salt, nonce, iters, len(plain))
    digest = hashlib.sha256(head + plain).digest()
    return head + plain + digest


def frame_size_from_prefix(prefix: bytes) -> int | None:
    need = len(MAGIC) + 2 + SALT_LEN + NONCE_LEN + 8
    if len(prefix) < need or not prefix.startswith(MAGIC):
        return None
    flags = prefix[len(MAGIC) + 1]
    length = struct.unpack(">I", prefix[need - 4 : need])[0]
    if length < 1 or length > MAX_PAYLOAD:
        return None
    mac = MAC_LEN if flags & FLAG_ENCRYPTED else CHECK_LEN
    return need + length + mac


def unpack_frame(blob: bytes, passphrase: str | None = None) -> HideFrame | None:
    size = frame_size_from_prefix(blob)
    if size is None or len(blob) < size:
        return None
    raw = blob[:size]
    pos = len(MAGIC)
    version, flags = struct.unpack(">BB", raw[pos : pos + 2])
    if version != VERSION:
        return None
    pos += 2
    salt = raw[pos : pos + SALT_LEN]
    pos += SALT_LEN
    nonce = raw[pos : pos + NONCE_LEN]
    pos += NONCE_LEN
    iters, length = struct.unpack(">II", raw[pos : pos + 8])
    pos += 8
    body = raw[pos : pos + length]
    tag = raw[pos + length :]
    encrypted = bool(flags & FLAG_ENCRYPTED)
    head = raw[: pos]
    if encrypted:
        if not passphrase:
            return HideFrame(payload=body, encrypted=True, text=None, raw=raw)
        try:
            stream_key, mac_key = derive_keys(passphrase, salt, iters)
        except ValueError:
            return None
        if not mac_ok(mac_key, head + body, tag):
            return None
        plain = xor_stream(body, stream_key, nonce)
    else:
        digest = hashlib.sha256(head + body).digest()
        if digest != tag:
            return None
        plain = body
    try:
        text = plain.decode("utf-8")
    except UnicodeDecodeError:
        return None
    if not text:
        return None
    return HideFrame(payload=plain, encrypted=encrypted, text=text, raw=raw)


def find_frame(blob: bytes, passphrase: str | None = None) -> HideFrame | None:
    start = blob.find(MAGIC)
    while start >= 0:
        hit = unpack_frame(blob[start:], passphrase=passphrase)
        if hit is not None:
            return hit
        start = blob.find(MAGIC, start + 1)
    return None
