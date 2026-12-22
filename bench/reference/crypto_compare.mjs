// mtcute's side of the MTProto crypto comparison (see crypto_compare.exs for workloads).
//
// mtcute's Node crypto provider runs AES-IGE in WebAssembly (@mtcute/wasm, SIMD build when
// available) and SHA-256 through node:crypto (OpenSSL). message_encrypt_1k and
// message_decrypt_1k call its AuthKey.encryptMessage / decryptMessage.
//
// mtcute isn't a dependency of this project. In a throwaway folder:
//
//     npm install @mtcute/node @mtcute/core
//     node bench/reference/crypto_compare.mjs --dir DIR --modules <folder>/node_modules
//
// Parallel workers are worker_threads, each with its own provider and WASM instance.
import { readFileSync, writeFileSync } from "node:fs";
import { createHash } from "node:crypto";
import { availableParallelism } from "node:os";
import { join, resolve } from "node:path";
import { pathToFileURL, fileURLToPath } from "node:url";
import { parseArgs } from "node:util";
import { Worker, isMainThread, parentPort, workerData } from "node:worker_threads";

const { values: args } = parseArgs({
  options: {
    dir: { type: "string" },
    modules: { type: "string" },
    seconds: { type: "string", default: "1" },
    "scale-seconds": { type: "string", default: "2" },
  },
});

const modules = resolve(isMainThread ? args.modules : workerData.modules);
const dir = isMainThread ? args.dir : workerData.dir;
const load = (path) => import(pathToFileURL(join(modules, path)).href);

const { NodeCryptoProvider } = await load("@mtcute/node/utils.js");
const { AuthKey } = await load("@mtcute/core/network/auth-key.js");
const wasmPkg = await load("@mtcute/wasm/index.js");
const Long = (await load("long/index.js")).default;

const crypto = new NodeCryptoProvider();
await crypto.initialize();

const raw = JSON.parse(readFileSync(join(dir, "fixture.json"), "utf8"));
const fx = Object.fromEntries(
  Object.entries(raw.hex).map(([k, v]) => [k, new Uint8Array(Buffer.from(v, "hex"))]),
);
const silent = { verbose() {}, warn() {}, debug() {}, info() {}, error() {} };
const authKey = new AuthKey(crypto, silent, {});
authKey.setup(fx.auth_key);
const salt = Long.fromBytesLE([...fx.salt]);
const sessionId = Long.fromBytesLE([...fx.session_id]);
const message = new Uint8Array([...fx.message_prefix, ...fx.body]);

const encryptMessage = () => authKey.encryptMessage(message, salt, sessionId);
const decryptMessage = () => {
  let body = null;
  authKey.decryptMessage(fx.server_packet, sessionId, (_msgId, _seqNo, reader) => {
    body = reader.raw(1024);
  });
  if (body === null) throw new Error("decrypt rejected");
  return body;
};
const ige = (data, encrypt) => {
  const aes = crypto.createAesIge(fx.key, fx.iv);
  return encrypt ? aes.encrypt(data) : aes.decrypt(data);
};

const workloads = {
  ige_encrypt_1k: () => ige(fx.pt_1k, true),
  ige_decrypt_1k: () => ige(fx.ct_1k, false),
  ige_encrypt_64k: () => ige(fx.pt_64k, true),
  ige_decrypt_64k: () => ige(fx.ct_64k, false),
  sha256_1k: () => crypto.sha256(fx.pt_1k),
  message_encrypt_1k: encryptMessage,
  message_decrypt_1k: decryptMessage,
};

// Same loop as the other scripts: clock checked after every call.
function timeLoop(fun, seconds) {
  const start = process.hrtime.bigint();
  const deadline = start + BigInt(Math.round(seconds * 1e9));
  let count = 0;
  for (;;) {
    fun();
    count++;
    const now = process.hrtime.bigint();
    if (now >= deadline) return (count * 1e9) / Number(now - start);
  }
}

const roundTrip = () => {
  encryptMessage();
  decryptMessage();
};

if (!isMainThread) {
  for (let i = 0; i < 20; i++) roundTrip();
  parentPort.postMessage("ready");
  parentPort.once("message", () => parentPort.postMessage(timeLoop(roundTrip, workerData.seconds)));
} else {
  const sha = (data) => createHash("sha256").update(data).digest("hex");
  const checks = {
    ige_1k_sha256: sha(ige(fx.pt_1k, true)),
    ige_64k_sha256: sha(ige(fx.pt_64k, true)),
    decrypted_body_sha256: sha(decryptMessage()),
    encrypted_packet: Buffer.from(encryptMessage()).toString("hex"),
  };

  const seconds = Number(args.seconds);
  const single = {};
  for (const [name, fun] of Object.entries(workloads)) {
    for (let i = 0; i < 20; i++) fun();
    const rates = [0, 1, 2].map(() => timeLoop(fun, seconds));
    const median = [...rates].sort((a, b) => a - b)[1];
    single[name] = { ops_per_second: median, us_per_op: 1e6 / median, repeats: rates };
    console.log(`${name}: ${(1e6 / median).toFixed(2)} us/op`);
  }

  const self = fileURLToPath(import.meta.url);
  const scaling = [];
  for (const n of [1, 2, 4, 8, 16, 24].filter((c) => c <= availableParallelism())) {
    const data = { modules, dir, seconds: Number(args["scale-seconds"]) };
    const workers = Array.from({ length: n }, () => new Worker(self, { workerData: data }));
    await Promise.all(workers.map((w) => new Promise((ok) => w.once("message", ok))));
    const rates = workers.map((w) => new Promise((ok) => w.once("message", ok)));
    workers.forEach((w) => w.postMessage("go"));
    const total = (await Promise.all(rates)).reduce((a, b) => a + b, 0);
    await Promise.all(workers.map((w) => w.terminate()));
    scaling.push({ workers: n, ops_per_second: total });
    console.log(`round trip x${n}: ${Math.round(total)} ops/s`);
  }

  const version = (pkg) =>
    JSON.parse(readFileSync(join(modules, pkg, "package.json"), "utf8")).version;
  const report = {
    library: `mtcute ${version("@mtcute/core")}`,
    backend: `@mtcute/wasm ${version("@mtcute/wasm")} IGE (SIMD: ${wasmPkg.SIMD_AVAILABLE}), node:crypto SHA-256`,
    runtime: `Node ${process.versions.node} (OpenSSL ${process.versions.openssl})`,
    workers: "worker_threads",
    checks,
    single,
    scaling,
  };
  writeFileSync(join(dir, "mtcute.json"), JSON.stringify(report));
}
