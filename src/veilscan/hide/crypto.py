from __future__ import annotations

import hashlib
import hmac
import os

KDF_ITERS = 120_000
SALT_LEN = 16
NONCE_LEN = 16
KEY_LEN = 32
MAC_LEN = 32
_STREAM_INFO = b"veilscan-hide-stream"
_MAC_INFO = b"veilscan-hide-mac"


def new_salt() -> bytes:
    return os.urandom(SALT_LEN)


def new_nonce() -> bytes:
    return os.urandom(NONCE_LEN)


def derive_keys(passphrase: str, salt: bytes, iters: int = KDF_ITERS) -> tuple[bytes, bytes]:
    if not passphrase:
        raise ValueError("passphrase is empty")
    if len(salt) != SALT_LEN:
        raise ValueError("salt length is invalid")
    if int(iters) < 1:
        raise ValueError("kdf iterations must be >= 1")
    material = hashlib.pbkdf2_hmac(
        "sha256",
        passphrase.encode("utf-8"),
        salt,
        int(iters),
        dklen=KEY_LEN * 2,
    )
    stream_key = hmac.new(material[:KEY_LEN], _STREAM_INFO, hashlib.sha256).digest()
    mac_key = hmac.new(material[KEY_LEN:], _MAC_INFO, hashlib.sha256).digest()
    return stream_key, mac_key


def xor_stream(data: bytes, key: bytes, nonce: bytes) -> bytes:
    if len(nonce) != NONCE_LEN:
        raise ValueError("nonce length is invalid")
    out = bytearray(len(data))
    offset = 0
    counter = 0
    while offset < len(data):
        block = hmac.new(key, nonce + counter.to_bytes(8, "big"), hashlib.sha256).digest()
        take = min(len(block), len(data) - offset)
        for i in range(take):
            out[offset + i] = data[offset + i] ^ block[i]
        offset += take
        counter += 1
    return bytes(out)


def mac_tag(mac_key: bytes, blob: bytes) -> bytes:
    return hmac.new(mac_key, blob, hashlib.sha256).digest()


def mac_ok(mac_key: bytes, blob: bytes, tag: bytes) -> bool:
    if len(tag) != MAC_LEN:
        return False
    return hmac.compare_digest(mac_tag(mac_key, blob), tag)
