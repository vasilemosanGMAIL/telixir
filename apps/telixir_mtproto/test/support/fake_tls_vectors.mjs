// Writes fake-TLS ClientHello vectors (Telixir.MTProto.Transport.FakeTls) with mtcute, an independent
// implementation: for each case, a seed, the proxy's domain and secret and a fixed time go in,
// and the hello comes out. Random bytes are a deterministic stream, SHA-256(seed <> counter)
// blocks, which Telixir.MTProto.FakeTlsTest replays, so both sides draw the same bytes in the same order.
//
// mtcute isn't a dependency of this project. To run, in a throwaway folder:
//
//     npm install @mtcute/node @mtcute/core
//     node fake_tls_vectors.mjs > fake_tls_vectors.txt
//
// Line format: "hello <seed> <domain> <secret> <unix time, 4 bytes> <hello>", all hex.

import { createHash, createHmac } from "node:crypto";
import { join } from "node:path";
import { pathToFileURL } from "node:url";

// The fake-TLS writer isn't in the package's exports: load its file from node_modules.
const core = join(process.cwd(), "node_modules", "@mtcute", "core");
const { generateFakeTlsHeader } = await import(
  pathToFileURL(join(core, "network/mtproxy/_fake-tls.js")).href
);

const hex = (bytes) => Buffer.from(bytes).toString("hex");

function deterministic(seed) {
  let counter = 0;
  let pool = Buffer.alloc(0);

  return {
    randomBytes(size) {
      while (pool.length < size) {
        const block = Buffer.alloc(4);
        block.writeUInt32BE(counter++);
        pool = Buffer.concat([pool, createHash("sha256").update(seed).update(block).digest()]);
      }
      const out = new Uint8Array(pool.subarray(0, size));
      pool = pool.subarray(size);
      return out;
    },
    hmacSha256(data, key) {
      return new Uint8Array(createHmac("sha256", key).update(data).digest());
    },
  };
}

const cases = [
  ["seed-1", "example.com", "00112233445566778899aabbccddeeff", 1_765_000_000],
  ["seed-2", "a.b", "ffeeddccbbaa99887766554433221100", 1_700_000_001],
  ["seed-3", "www.some-quite-long-subdomain.example.org", "0f0e0d0c0b0a09080706050403020100", 4_000_000_000],
];

for (const [seed, domain, secret, time] of cases) {
  const realNow = Date.now;
  Date.now = () => time * 1000;
  const hello = await generateFakeTlsHeader(
    new Uint8Array(Buffer.from(domain)),
    new Uint8Array(Buffer.from(secret, "hex")),
    deterministic(Buffer.from(seed)),
  );
  Date.now = realNow;
  const timeBytes = Buffer.alloc(4);
  timeBytes.writeUInt32BE(time >>> 0);
  console.log(["hello", hex(Buffer.from(seed)), hex(Buffer.from(domain)), secret, hex(timeBytes), hex(hello)].join(" "));
}
