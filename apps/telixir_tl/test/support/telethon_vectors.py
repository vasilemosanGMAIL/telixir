"""Generates TL byte vectors with Telethon, to cross-check Telixir.TL.Api and Telixir.TL.MTProto.

For every combinator in our schema that Telethon also has (same constructor id and the same
field names), this builds a random object from our schema's types, serialises it with Telethon,
and writes one line per object: `<schema> <name> <hex>`. The Elixir test decodes each line and
re-encodes it, so both directions are checked against an independent implementation.

Telethon isn't a dependency of this project. To regenerate, in a throwaway venv:

    python -m venv venv && venv/bin/pip install telethon
    venv/bin/python -I apps/telixir_tl/test/support/telethon_vectors.py > apps/telixir_tl/test/fixtures/telethon_vectors.txt

The output is deterministic for a given Telethon version (fixed random seed).
"""

import inspect
import random
import re
import sys
from pathlib import Path

import telethon
from telethon.tl import alltlobjects

SCHEMA_DIR = Path(__file__).resolve().parents[2] / "schema"
SKIP = {"vector", "true", "boolTrue", "boolFalse", "gzip_packed"}
MAX_DEPTH = 2

rng = random.Random(232)


def parse(path):
    combinators, section = [], "types"
    for line in path.read_text().splitlines():
        line = line.split("//")[0].strip()
        if line in ("---functions---", "---types---"):
            section = line.strip("-")
            continue
        m = re.match(r"^([\w.]+)#([0-9a-f]+) (.*?)= ([\w.<>]+);$", line)
        if not m:
            continue
        name, cid, args, result = m.groups()
        params = []
        for arg in args.split():
            if arg.startswith("{"):
                continue
            pname, ptype = arg.split(":", 1)
            flag = None
            if "?" in ptype:
                cond, ptype = ptype.split("?")
                field, bit = cond.split(".")
                flag = (field, int(bit))
            params.append((pname, ptype, flag))
        combinators.append(
            {"name": name, "id": int(cid, 16), "params": params, "result": result, "section": section}
        )
    return combinators


def telethon_class(combinator):
    cls = alltlobjects.tlobjects.get(combinator["id"])
    if cls is None:
        return None
    wanted = [p[0] for p in combinator["params"] if p[1] != "#"]
    have = [p for p in inspect.signature(cls.__init__).parameters if p != "self"]
    return cls if sorted(wanted) == sorted(have) else None


def build_index(combinators):
    usable = {}
    for c in combinators:
        if c["name"] in SKIP:
            continue
        cls = telethon_class(c)
        if cls is not None:
            usable[c["name"]] = (c, cls)
    by_type = {}
    for c, cls in usable.values():
        if c["section"] == "types":
            by_type.setdefault(c["result"], []).append((c, cls))
    return usable, by_type


def value(ptype, depth, by_type):
    if ptype == "int":
        # Telethon packs some `int` fields as unsigned, so stay in the shared range.
        return rng.randint(0, 2**31 - 1)
    if ptype == "long":
        return rng.randint(-(2**63), 2**63 - 1)
    if ptype == "double":
        return rng.choice([0.0, 1.5, -2.25, rng.uniform(-1e9, 1e9)])
    if ptype == "int128":
        return rng.randint(0, 2**127)
    if ptype == "int256":
        return rng.randint(0, 2**255)
    if ptype == "string":
        size = rng.choice([0, 1, 3, 4, 7, 253, 254, 300])
        return "".join(rng.choice("abcxyz é€") for _ in range(size // 2 if size > 200 else size))
    if ptype == "bytes":
        return bytes(rng.getrandbits(8) for _ in range(rng.choice([0, 1, 2, 3, 4, 5, 254, 257])))
    if ptype == "Bool":
        return rng.choice([True, False])
    if ptype.lower().startswith("vector<"):
        inner = ptype[7:-1]
        return [value(inner, depth + 1, by_type) for _ in range(rng.randint(0, 2))]
    if ptype == "!X":
        return alltlobjects.tlobjects[0xC4F9186B]()  # help.getConfig
    return obj(ptype, depth, by_type)


class Unbuildable(Exception):
    pass


def obj(ptype, depth, by_type):
    options = by_type.get(ptype, [])
    if depth >= MAX_DEPTH:
        options = [o for o in options if all(p[1] in PRIMITIVES or p[2] for p in o[0]["params"])]
    if not options:
        raise Unbuildable(ptype)
    c, cls = rng.choice(options)
    return instance(c, cls, depth + 1, by_type)


PRIMITIVES = {"int", "long", "double", "int128", "int256", "string", "bytes", "Bool", "#"}


def instance(c, cls, depth, by_type):
    bits = {}
    kwargs = {}
    for pname, ptype, flag in c["params"]:
        if ptype == "#":
            continue
        if flag is None:
            kwargs[pname] = value(ptype, depth, by_type)
            continue
        key = flag
        if key not in bits:
            bits[key] = depth < MAX_DEPTH and rng.random() < 0.6
        if not bits[key]:
            kwargs[pname] = None
        elif ptype == "true":
            kwargs[pname] = True
        else:
            try:
                kwargs[pname] = value(ptype, depth, by_type)
            except Unbuildable:
                bits[key] = False
                kwargs[pname] = None
    # A bit shared by several fields: if one couldn't be built, clear them all.
    for pname, ptype, flag in c["params"]:
        if flag is not None and not bits[flag]:
            kwargs[pname] = None
    return cls(**kwargs)


def main():
    print(f"# telethon {telethon.__version__}, layer {alltlobjects.LAYER}, seed 232")
    skipped = 0
    for schema in ("mtproto_api.tl", "telegram_api.tl"):
        combinators = parse(SCHEMA_DIR / schema)
        usable, by_type = build_index(combinators)
        for name in sorted(usable):
            c, cls = usable[name]
            try:
                data = bytes(instance(c, cls, 0, by_type))
            except (Unbuildable, ValueError, TypeError, OverflowError, AttributeError):
                skipped += 1
                continue
            except Exception as error:  # struct.error and friends from Telethon's packers
                print(f"skip {name}: {error!r}", file=sys.stderr)
                skipped += 1
                continue
            print(f"{schema.split('_')[0]} {name} {data.hex()}")
    print(f"skipped {skipped}", file=sys.stderr)


if __name__ == "__main__":
    sys.exit(main())
