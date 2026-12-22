// The same login check as live_login.exs, with mtcute (Node), to tell our bugs from Telegram's.
//
// If mtcute's code doesn't arrive either, the cause is on Telegram's side (or the account's),
// not in this library. Runs against PRODUCTION with your own account:
//
//   1. send the code and show how Telegram says it sent it (type, length, next type, timeout)
//   2. press Enter instead of a code to ask Telegram to resend it another way (auth.resendCode)
//   3. sign in (2FA password hidden), then log out
//
// The session is in memory only (MemoryStorage) and is logged out at the end. The phone
// number, code, password and API hash are never printed.
//
// mtcute isn't a dependency of this project. In a throwaway folder:
//
//     npm install @mtcute/node @mtcute/core
//     $env:TG_API_ID = "..."; $env:TG_API_HASH = "..."
//     node apps/telixir/scripts/mtcute_login_check.mjs --modules <folder>/node_modules
import { createInterface } from "node:readline";
import { join, resolve } from "node:path";
import { pathToFileURL } from "node:url";
import { parseArgs } from "node:util";

const { values: args } = parseArgs({ options: { modules: { type: "string" } } });
if (!args.modules) {
  console.error("pass --modules <folder>/node_modules (where @mtcute/node is installed)");
  process.exit(2);
}

const load = (path) => import(pathToFileURL(join(resolve(args.modules), path)).href);
const { TelegramClient } = await load("@mtcute/node/index.js");
const { MemoryStorage } = await load("@mtcute/core/index.js");

const apiId = process.env.TG_API_ID;
const apiHash = process.env.TG_API_HASH;
if (!/^\d+$/.test(apiId ?? "") || !apiHash) {
  console.error("set TG_API_ID (numeric) and TG_API_HASH first");
  process.exit(1);
}

const rl = createInterface({
  input: process.stdin,
  output: process.stdout,
  terminal: Boolean(process.stdin.isTTY),
});

// Every Telegram call gives up after 30 s instead of waiting forever.
const limit = () => AbortSignal.timeout(30_000);
const ask = (text) => new Promise((done) => rl.question(text, (answer) => done(answer.trim())));

// Hidden input: echo nothing while the password is typed.
const askHidden = (text) => {
  const write = rl._writeToOutput;
  rl._writeToOutput = (chunk) => {
    if (chunk.includes(text)) write.call(rl, chunk);
  };
  return ask(text).then((answer) => {
    rl._writeToOutput = write;
    process.stdout.write("\n");
    return answer;
  });
};

const describe = (sent) =>
  `${sent.type}, length ${sent.length}, next ${sent.nextType}, timeout ${sent.timeout}`;

const errorText = (error) =>
  error && error.text
    ? `${error.text} (${error.code})`
    : `${error?.name ?? "error"} (no answer from Telegram in time?)`;

const tg = new TelegramClient({
  apiId: Number(apiId),
  apiHash,
  storage: new MemoryStorage(),
  disableUpdates: true,
  logLevel: 1,
});

let loggedIn = false;
let failed = false;

try {
  await tg.connect();
  const phone = await ask("Phone number, international format (+...): ");
  let sent = await tg.sendCode({ phone, abortSignal: limit() });
  console.log(`  code sent: ${describe(sent)}`);

  let code = "";
  while (!code) {
    code = await ask("Code (Enter = ask Telegram to resend it another way): ");
    if (!code) {
      sent = await tg.resendCode({
        phone,
        phoneCodeHash: sent.phoneCodeHash,
        abortSignal: limit(),
      });
      console.log(`  resent: ${describe(sent)}`);
    }
  }

  try {
    await tg.signIn({
      phone,
      phoneCodeHash: sent.phoneCodeHash,
      phoneCode: code,
      abortSignal: limit(),
    });
  } catch (error) {
    if (error?.text !== "SESSION_PASSWORD_NEEDED") throw error;
    const password = await askHidden("2FA password: ");
    await tg.checkPassword({ password, abortSignal: limit() });
  }

  loggedIn = true;
  await tg.getMe();
  console.log("  ok - logged in");
} catch (error) {
  failed = true;
  console.log(`FAIL: ${errorText(error)}`);
} finally {
  if (loggedIn) {
    await tg.logOut();
    console.log("  ok - logged out");
  }
  rl.close();
  await tg.destroy();
}

console.log(failed ? "FAIL" : "PASS");
process.exit(failed ? 1 : 0);
