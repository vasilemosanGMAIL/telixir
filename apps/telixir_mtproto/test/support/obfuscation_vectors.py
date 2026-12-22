"""Generates obfuscated-transport vectors with Telethon, to cross-check Telixir.MTProto.Transport.Obfuscated.

Each line: `obfuscated <init> <tag> <dc> <secret> <header> <payload> <encrypted> <server> <decrypted>`,
hex, where `init` is the 64 random bytes the client starts from, `dc` the 2-byte signed DC id,
`secret` an MTProxy secret (empty for a direct connection), `header` the 64 bytes sent first,
`encrypted` the client's encryption of `payload` right after the header, and `decrypted` the
client's decryption of `server` bytes.

Telethon's direct mode (ObfuscatedIO) keeps bytes 60-61 random instead of writing the DC id,
so the generator draws init bytes that already hold it: both forms then give the same header.

Telethon isn't a dependency of this project. To regenerate, in a throwaway venv:

    python -m venv venv && venv/bin/pip install telethon
    venv/bin/python -I apps/telixir_mtproto/test/support/obfuscation_vectors.py > apps/telixir_mtproto/test/fixtures/obfuscation_vectors.txt
"""

import os
import random

import telethon
from telethon.network.connection.tcpintermediate import (
    IntermediatePacketCodec,
    RandomizedIntermediatePacketCodec,
)
from telethon.network.connection.tcpmtproxy import MTProxyIO
from telethon.network.connection.tcpobfuscated import ObfuscatedIO

rng = random.Random(7)
FORBIDDEN = (b"HEAD", b"PVrG", b"POST", b"GET ", b"OPTI", b"\x16\x03\x01\x02",
             b"\xdd\xdd\xdd\xdd", b"\xee\xee\xee\xee")


def init_for(dc):
    while True:
        init = bytearray(rng.randbytes(64))
        init[60:62] = dc.to_bytes(2, "little", signed=True)
        if init[0] != 0xEF and bytes(init[:4]) not in FORBIDDEN and init[4:8] != b"\0\0\0\0":
            return bytes(init)


def with_urandom(init, build):
    original = os.urandom
    os.urandom = lambda n: init
    try:
        return build()
    finally:
        os.urandom = original


def line(init, codec, dc, secret, build):
    header, encryptor, decryptor = with_urandom(init, build)
    payload = rng.randbytes(rng.randint(1, 300))
    server = rng.randbytes(rng.randint(1, 300))
    encrypted = encryptor.encrypt(payload)
    decrypted = decryptor.encrypt(server)
    dc_bytes = dc.to_bytes(2, "little", signed=True)
    fields = [init, codec.obfuscate_tag, dc_bytes, secret, bytes(header), payload, encrypted,
              server, decrypted]
    print("obfuscated " + " ".join(f.hex() for f in fields))


print(f"# telethon {telethon.__version__}, seed 7")

for dc in (2, 4, 10002):
    init = init_for(dc)
    line(init, IntermediatePacketCodec, dc, b"",
         lambda: ObfuscatedIO.init_header(IntermediatePacketCodec))

for codec, dc, prefix in ((IntermediatePacketCodec, 2, b""),
                          (IntermediatePacketCodec, 10003, b""),
                          (RandomizedIntermediatePacketCodec, -4, b"\xdd"),
                          (RandomizedIntermediatePacketCodec, 5, b"\xdd")):
    init = init_for(dc)
    secret = prefix + rng.randbytes(16)
    line(init, codec, dc, secret, lambda: MTProxyIO.init_header(secret, dc, codec))
