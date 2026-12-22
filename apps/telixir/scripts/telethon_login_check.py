"""The same login check as live_login.exs, with Telethon, to tell our bugs from Telegram's.

If Telethon's code doesn't arrive either, the cause is on Telegram's side (or the account's),
not in this library. Runs against PRODUCTION with your own account:

  1. send the code and show how Telegram says it sent it (type, length, next type, timeout)
  2. press Enter instead of a code to ask Telegram to resend it another way (auth.resendCode)
  3. sign in (2FA password hidden), then log out

The session is in memory only (StringSession) and is logged out at the end. The phone
number, code, password and API hash are never printed.

Telethon isn't a dependency of this project. In a throwaway venv:

    python -m venv venv && venv/Scripts/pip install telethon
    $env:TG_API_ID = "..."; $env:TG_API_HASH = "..."
    venv/Scripts/python -I apps/telixir/scripts/telethon_login_check.py
"""

import asyncio
import getpass
import os
import sys

from telethon import TelegramClient, errors, functions
from telethon.sessions import StringSession


def describe(sent):
    kind = type(sent.type).__name__
    length = getattr(sent.type, "length", None)
    next_type = type(sent.next_type).__name__ if sent.next_type else "none"
    return f"{kind}, length {length}, next {next_type}, timeout {sent.timeout}"


async def sign_in(client, phone, sent):
    while True:
        code = input("Code (Enter = ask Telegram to resend it another way): ").strip()
        if code:
            break
        sent = await client(functions.auth.ResendCodeRequest(phone, sent.phone_code_hash))
        print(f"  resent: {describe(sent)}")

    try:
        await client.sign_in(phone=phone, code=code, phone_code_hash=sent.phone_code_hash)
    except errors.SessionPasswordNeededError:
        await client.sign_in(password=getpass.getpass("2FA password: "))


async def main():
    api_id, api_hash = os.environ.get("TG_API_ID"), os.environ.get("TG_API_HASH")
    if not (api_id and api_id.isdigit() and api_hash):
        sys.exit("set TG_API_ID (numeric) and TG_API_HASH first")

    client = TelegramClient(StringSession(), int(api_id), api_hash)
    await client.connect()
    failed = False
    try:
        phone = input("Phone number, international format (+...): ").strip()
        sent = await client.send_code_request(phone)
        print(f"  code sent: {describe(sent)}")
        await sign_in(client, phone, sent)
        await client.get_me()
        print("  ok - logged in")
    except errors.RPCError as error:
        failed = True
        print(f"FAIL: {type(error).__name__} ({error.code}: {error.message})")
    finally:
        if await client.is_user_authorized():
            await client.log_out()
            print("  ok - logged out")
        await client.disconnect()

    print("FAIL" if failed else "PASS")
    sys.exit(1 if failed else 0)


asyncio.run(main())
