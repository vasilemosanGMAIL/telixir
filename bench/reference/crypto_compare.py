"""Telethon's side of the MTProto crypto comparison (see crypto_compare.exs for workloads).

Telethon picks its AES-IGE backend at import: cryptg (compiled) if installed, else OpenSSL's
AES_ige_* through ctypes if found, else pyaes (pure Python). `--backend python` forces pyaes.
Hashing is hashlib (OpenSSL) either way.

message_encrypt_1k calls MTProtoState.encrypt_message_data. message_decrypt_1k runs the steps
of MTProtoState.decrypt_message_data with Telethon's own functions (_calc_key, AES.decrypt_ige,
the msg_key check, header read) but stops before its TL object parse and msg_id bookkeeping,
so it does the same work as the other two libraries.

Telethon isn't a dependency of this project. In a throwaway venv (cryptg needs a Python
version it ships wheels for):

    python -m venv venv && venv/Scripts/pip install telethon cryptg
    venv/Scripts/python -I bench/reference/crypto_compare.py --dir DIR --backend cryptg
    venv/Scripts/python -I bench/reference/crypto_compare.py --dir DIR --backend python
"""

import argparse
import collections
import hashlib
import json
import logging
import multiprocessing
import os
import platform
import statistics
import struct
import sys
import time
from importlib import metadata


def load(dir_, backend):
    import telethon.crypto.aes as aes_module
    from telethon.crypto import AES, AuthKey
    from telethon.network.mtprotostate import MTProtoState

    if backend == "python":
        aes_module.cryptg = None
    elif aes_module.cryptg is None:
        sys.exit("cryptg is not installed")

    with open(os.path.join(dir_, "fixture.json"), encoding="utf-8") as f:
        raw = json.load(f)
    fx = {k: bytes.fromhex(v) for k, v in raw["hex"].items()}
    auth = AuthKey(fx["auth_key"])
    state = MTProtoState(auth, collections.defaultdict(lambda: logging.getLogger("bench")))
    state.salt = struct.unpack("<q", fx["salt"])[0]
    state.id = struct.unpack("<q", fx["session_id"])[0]
    message = fx["message_prefix"] + fx["body"]
    key, iv = fx["key"], fx["iv"]
    sha256 = hashlib.sha256

    def encrypt_message():
        return state.encrypt_message_data(message)

    def decrypt_message():
        packet = fx["server_packet"]
        if struct.unpack("<Q", packet[:8])[0] != auth.key_id:
            raise ValueError("auth key id")
        msg_key = packet[8:24]
        aes_key, aes_iv = MTProtoState._calc_key(auth.key, msg_key, False)
        plain = AES.decrypt_ige(packet[24:], aes_key, aes_iv)
        if msg_key != sha256(auth.key[96:128] + plain).digest()[8:24]:
            raise ValueError("msg_key")
        _salt, _session, _msg_id, _seq, length = struct.unpack("<qqqii", plain[:32])
        return plain[32:32 + length]

    workloads = {
        "ige_encrypt_1k": lambda: AES.encrypt_ige(fx["pt_1k"], key, iv),
        "ige_decrypt_1k": lambda: AES.decrypt_ige(fx["ct_1k"], key, iv),
        "ige_encrypt_64k": lambda: AES.encrypt_ige(fx["pt_64k"], key, iv),
        "ige_decrypt_64k": lambda: AES.decrypt_ige(fx["ct_64k"], key, iv),
        "sha256_1k": lambda: sha256(fx["pt_1k"]).digest(),
        "message_encrypt_1k": encrypt_message,
        "message_decrypt_1k": decrypt_message,
    }
    return fx, workloads, encrypt_message, decrypt_message


def time_loop(fun, seconds):
    """Same loop as the other scripts: clock checked after every call."""
    start = time.perf_counter_ns()
    deadline = start + int(seconds * 1e9)
    count = 0
    while True:
        fun()
        count += 1
        now = time.perf_counter_ns()
        if now >= deadline:
            return count * 1e9 / (now - start)


def worker(dir_, backend, seconds, barrier, results):
    _fx, _workloads, encrypt_message, decrypt_message = load(dir_, backend)

    def round_trip():
        encrypt_message()
        decrypt_message()

    for _ in range(20):
        round_trip()
    barrier.wait()
    results.put(time_loop(round_trip, seconds))


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--dir", required=True)
    parser.add_argument("--backend", choices=["cryptg", "python"], required=True)
    parser.add_argument("--seconds", type=float, default=1.0)
    parser.add_argument("--scale-seconds", type=float, default=2.0)
    args = parser.parse_args()

    fx, workloads, encrypt_message, decrypt_message = load(args.dir, args.backend)
    from telethon.crypto import AES

    sha = lambda data: hashlib.sha256(data).hexdigest()
    checks = {
        "ige_1k_sha256": sha(AES.encrypt_ige(fx["pt_1k"], fx["key"], fx["iv"])),
        "ige_64k_sha256": sha(AES.encrypt_ige(fx["pt_64k"], fx["key"], fx["iv"])),
        "decrypted_body_sha256": sha(decrypt_message()),
        "encrypted_packet": encrypt_message().hex(),
    }

    single = {}
    for name, fun in workloads.items():
        for _ in range(3 if name.endswith("64k") and args.backend == "python" else 20):
            fun()
        rates = [time_loop(fun, args.seconds) for _ in range(3)]
        median = statistics.median(rates)
        single[name] = {"ops_per_second": median, "us_per_op": 1e6 / median, "repeats": rates}
        print(f"{name}: {1e6 / median:.2f} us/op", flush=True)

    ctx = multiprocessing.get_context("spawn")
    scaling = []
    for n in [c for c in [1, 2, 4, 8, 16, 24] if c <= os.cpu_count()]:
        barrier = ctx.Barrier(n)
        results = ctx.Queue()
        procs = [
            ctx.Process(target=worker,
                        args=(args.dir, args.backend, args.scale_seconds, barrier, results))
            for _ in range(n)
        ]
        for p in procs:
            p.start()
        total = sum(results.get() for _ in range(n))
        for p in procs:
            p.join()
        scaling.append({"workers": n, "ops_per_second": total})
        print(f"round trip x{n}: {total:.0f} ops/s", flush=True)

    backend = ("cryptg " + metadata.version("cryptg") + " (compiled IGE)"
               if args.backend == "cryptg" else "pyaes (pure Python IGE)")
    report = {
        "library": "Telethon " + metadata.version("telethon"),
        "backend": backend + ", hashlib SHA-256",
        "runtime": "Python " + platform.python_version(),
        "workers": "processes",
        "checks": checks,
        "single": single,
        "scaling": scaling,
    }
    with open(os.path.join(args.dir, f"telethon_{args.backend}.json"), "w", encoding="utf-8") as f:
        json.dump(report, f)


if __name__ == "__main__":
    main()
