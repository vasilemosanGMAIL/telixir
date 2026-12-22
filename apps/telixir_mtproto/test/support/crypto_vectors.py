"""Generates MTProto crypto vectors with Telethon, to cross-check the mtproto app.

Each output line is `<kind> <hex fields...>`:

    ige      key iv plaintext ciphertext
    tmp_aes  server_nonce new_nonce key iv
    pq       pq p q
    auth_key key id aux_hash new_nonce hash1 hash2 hash3
    msg_keys auth_key msg_key client_key client_iv server_key server_iv
    message  auth_key salt session_id msg_id seq_no body padding packet
    srp      password salt1 salt2 g p srp_b srp_id a A M1 verifier

`crypto_vectors.mjs` then checks the ige, tmp_aes, pq, msg_keys and srp lines against mtcute. RSA_PAD has no
vectors: Telethon 1.45 still uses the older RSA scheme and mtcute keeps its RSA_PAD private, so
it is checked by the live exchange with a test DC and by the fake server in the tests.

Telethon isn't a dependency of this project. To regenerate, in a throwaway venv:

    python -m venv venv && venv/bin/pip install telethon
    venv/bin/python -I apps/telixir_mtproto/test/support/crypto_vectors.py > apps/telixir_mtproto/test/fixtures/crypto_vectors.txt
"""

import os
import random
import struct

import telethon
from telethon.crypto import AES, AuthKey, Factorization
from telethon.network.mtprotostate import MTProtoState
from telethon import password as tl_password
from telethon.tl import types
from telethon.helpers import generate_key_data_from_nonce

rng = random.Random(1)


def rand(n):
    return bytes(rng.getrandbits(8) for _ in range(n))


def prime(bits):
    while True:
        n = rng.getrandbits(bits) | (1 << (bits - 1)) | 1
        if all(n % d for d in range(3, int(n**0.5) + 1, 2)):
            return n


def ige():
    for size in (16, 32, 48, 256, 1024):
        key, iv, data = rand(32), rand(32), rand(size)
        print("ige", key.hex(), iv.hex(), data.hex(), AES.encrypt_ige(data, key, iv).hex())


def tmp_aes():
    for _ in range(4):
        server_nonce, new_nonce = rand(16), rand(32)
        key, iv = generate_key_data_from_nonce(
            int.from_bytes(server_nonce, "little", signed=True),
            int.from_bytes(new_nonce, "little", signed=True),
        )
        print("tmp_aes", server_nonce.hex(), new_nonce.hex(), key.hex(), iv.hex())


def pq():
    for _ in range(6):
        p, q = sorted((prime(31), prime(31)))
        product = p * q
        found = sorted(Factorization.factorize(product))
        assert found == [p, q], (product, found)
        print("pq", f"{product:016x}", f"{p:08x}", f"{q:08x}")


def auth_key():
    for _ in range(3):
        key, new_nonce = rand(256), rand(32)
        auth = AuthKey(key)
        nonce_int = int.from_bytes(new_nonce, "little", signed=True)
        hashes = [
            auth.calc_new_nonce_hash(nonce_int, n).to_bytes(16, "little", signed=True).hex()
            for n in (1, 2, 3)
        ]
        key_id = struct.pack("<Q", auth.key_id).hex()
        aux = struct.pack("<Q", auth.aux_hash).hex()
        print("auth_key", key.hex(), key_id, aux, new_nonce.hex(), *hashes)



def msg_keys():
    for _ in range(4):
        auth, msg_key = rand(256), rand(16)
        client = MTProtoState._calc_key(auth, msg_key, True)
        server = MTProtoState._calc_key(auth, msg_key, False)
        fields = [auth, msg_key, *client, *server]
        print("msg_keys", *(f.hex() for f in fields))


def message():
    real_urandom = os.urandom
    try:
        for size in (4, 16, 100, 1000):
            key, salt, session_id, body = rand(256), rand(8), rand(8), rand(size)
            msg_id, seq_no = rng.getrandbits(60) * 4, rng.getrandbits(16) * 2 + 1
            used = []

            def fake(n):
                chunk = rand(n)
                used.append(chunk)
                return chunk

            state = MTProtoState(AuthKey(key), loggers=__import__("collections").defaultdict(__import__("logging").getLogger))
            state.salt = struct.unpack("<q", salt)[0]
            state.id = struct.unpack("<q", session_id)[0]
            data = struct.pack("<qii", msg_id, seq_no, len(body)) + body
            os.urandom = fake
            packet = state.encrypt_message_data(data)
            os.urandom = real_urandom
            fields = [key, salt, session_id, struct.pack(">q", msg_id), struct.pack(">i", seq_no), body, used[0], packet]
            print("message", *(f.hex() for f in fields))
    finally:
        os.urandom = real_urandom


# Telegram's DH prime (the one its DCs serve); the 2FA algorithm uses the same p and g = 3.
PRIME = int(
    "C71CAEB9C6B1C9048E6C522F70F13F73980D40238E3E21C14934D037563D930F48198A0AA7C14058229493D2"
    "2530F4DBFA336F6E0AC925139543AED44CCE7C3720FD51F69458705AC68CD4FE6B6B13ABDC9746512969328"
    "454F18FAF8C595F642477FE96BB2A941D5BCD1D4AC8CC49880708FA9B378E3C4F3A9060BEE67CF9A4A4A695"
    "811051907E162753B56B0F6B410DBA74D8A84B2A14B3144E0EF1284754FD17ED950D5965B4B9DD46582DB11"
    "78D169C6BC465B0D6FF9CA3928FEF5B9AE4E418FC15E83EBEA0F87FA9FF5EED70050DED2849F47BF959D956"
    "850CE929851F0D8115F635B105EE2E4E15D04B2454BF6F4FADF034B10403119CD8E3B92FCC5B",
    16,
)


def srp():
    real_urandom = os.urandom
    try:
        for password in ("correct horse", "pässwörd 2FA", ""):
            salt1, salt2 = rand(40), rand(16)
            algo = types.PasswordKdfAlgoSHA256SHA256PBKDF2HMACSHA512iter100000SHA256ModPow(
                salt1, salt2, 3, PRIME.to_bytes(256, "big"))
            verifier = tl_password.compute_digest(algo, password)
            v = int.from_bytes(verifier, "big")
            k = int.from_bytes(tl_password.sha256(PRIME.to_bytes(256, "big"), (3).to_bytes(256, "big")), "big")
            server_b = int.from_bytes(rand(256), "big")
            srp_b = ((k * v + pow(3, server_b, PRIME)) % PRIME).to_bytes(256, "big")
            srp_id = rng.getrandbits(62)
            request = types.account.Password(
                new_algo=algo, new_secure_algo=None, secure_random=b"",
                has_password=True, current_algo=algo, srp_B=srp_b, srp_id=srp_id)
            a = rand(256)
            os.urandom = lambda n: a
            check = tl_password.compute_check(request, password)
            os.urandom = real_urandom
            fields = [password.encode(), salt1, salt2, (3).to_bytes(4, "big"), PRIME.to_bytes(256, "big"),
                      srp_b, srp_id.to_bytes(8, "big"), a, check.A, check.M1, verifier]
            print("srp", *(f.hex() for f in fields))
    finally:
        os.urandom = real_urandom


if __name__ == "__main__":
    print(f"# telethon {telethon.__version__}, seed 1")
    ige()
    tmp_aes()
    pq()
    auth_key()
    msg_keys()
    message()
    srp()
