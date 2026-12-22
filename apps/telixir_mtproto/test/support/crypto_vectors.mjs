// Checks the ige, tmp_aes, pq, msg_keys and srp lines of crypto_vectors.txt (made with Telethon by
// crypto_vectors.py) against mtcute, an independent implementation. Prints one summary line
// and exits non-zero on any disagreement.
//
// mtcute isn't a dependency of this project. To run, in a throwaway folder:
//
//     npm install @mtcute/node @mtcute/core
//     node crypto_vectors.mjs <path to crypto_vectors.txt>

import { readFileSync } from "node:fs";
import {
  NodeCryptoProvider,
  computeNewPasswordHash,
  computeSrpParams,
  createAesIgeForMessage,
  factorizePQSync,
  generateKeyAndIvFromNonce,
} from "@mtcute/node/utils.js";

const crypto = new NodeCryptoProvider();
await crypto.initialize();

const hex = (bytes) => Buffer.from(bytes).toString("hex");
const bytes = (text) => new Uint8Array(Buffer.from(text, "hex"));
const counts = { ige: 0, tmp_aes: 0, pq: 0, msg_keys: 0, srp: 0 };
const failures = [];

for (const line of readFileSync(process.argv[2], "utf8").split(/\r?\n/)) {
  const [kind, ...fields] = line.split(" ");

  if (kind === "ige") {
    const [key, iv, plain, cipher] = fields;
    const got = hex(crypto.createAesIge(bytes(key), bytes(iv)).encrypt(bytes(plain)));
    if (got !== cipher) failures.push(line);
    counts.ige++;
  } else if (kind === "tmp_aes") {
    const [serverNonce, newNonce, key, iv] = fields;
    const [gotKey, gotIv] = generateKeyAndIvFromNonce(crypto, bytes(serverNonce), bytes(newNonce));
    if (hex(gotKey) !== key || hex(gotIv) !== iv) failures.push(line);
    counts.tmp_aes++;
  } else if (kind === "pq") {
    const [pq, p, q] = fields;
    const [gotP, gotQ] = factorizePQSync(crypto, bytes(pq));
    const found = [BigInt(`0x${hex(gotP)}`), BigInt(`0x${hex(gotQ)}`)].sort((a, b) => (a < b ? -1 : 1));
    if (found[0] !== BigInt(`0x${p}`) || found[1] !== BigInt(`0x${q}`)) failures.push(line);
    counts.pq++;
  } else if (kind === "msg_keys") {
    // mtcute doesn't expose the derived key and IV, so compare what both encrypt to.
    const [authKey, msgKey, clientKey, clientIv, serverKey, serverIv] = fields;
    const plain = new Uint8Array(64).fill(7);
    for (const [client, key, iv] of [[true, clientKey, clientIv], [false, serverKey, serverIv]]) {
      const theirs = hex(createAesIgeForMessage(crypto, bytes(authKey), bytes(msgKey), client).encrypt(plain));
      const ours = hex(crypto.createAesIge(bytes(key), bytes(iv)).encrypt(plain));
      if (theirs !== ours) failures.push(line);
    }
    counts.msg_keys++;
  } else if (kind === "srp") {
    const [password, salt1, salt2, g, p, srpB, srpId, a, A, M1, verifier] = fields;
    const algo = () => ({
      _: "passwordKdfAlgoSHA256SHA256PBKDF2HMACSHA512iter100000SHA256ModPow",
      salt1: bytes(salt1),
      salt2: bytes(salt2),
      g: parseInt(g, 16),
      p: bytes(p),
    });
    const text = Buffer.from(password, "hex").toString("utf8");
    const random = crypto.randomBytes;
    crypto.randomBytes = () => bytes(a);
    const check = await computeSrpParams(crypto, { currentAlgo: algo(), srpB: bytes(srpB), srpId: BigInt(`0x${srpId}`) }, text);
    crypto.randomBytes = random;
    if (hex(check.A) !== A || hex(check.M1) !== M1) failures.push(line);
    // computeNewPasswordHash appends 32 random bytes to salt1; give it none to add.
    const fill = crypto.randomFill;
    crypto.randomFill = () => {};
    const shorter = algo();
    shorter.salt1 = shorter.salt1.subarray(0, shorter.salt1.length - 32);
    const newSalt = bytes(salt1).subarray(shorter.salt1.length);
    crypto.randomFill = (buf) => buf.set(newSalt);
    const theirs = hex(await computeNewPasswordHash(crypto, shorter, text));
    crypto.randomFill = fill;
    if (theirs !== verifier) failures.push(line);
    counts.srp++;
  }
}

console.log(`mtcute agrees: ${JSON.stringify(counts)}, failures: ${failures.length}`);
for (const line of failures) console.log(`FAIL ${line.slice(0, 120)}`);
process.exit(failures.length === 0 ? 0 : 1);
