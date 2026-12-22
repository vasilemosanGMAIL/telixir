# Security policy

## Reporting a vulnerability

Please **don't open a public issue** for a security problem. Report it privately on GitHub: open the
repository's **Security** tab and choose **Report a vulnerability**. Only the maintainers can see it.

Say which version you use, what an attacker can do, and how to reproduce it. Never include real
credentials: no session files, auth keys, API hashes, bot tokens, phone numbers or message
contents. Synthetic data is enough.

This is a small project, so there is no guaranteed response time. You'll get an answer in the
private report, and credit in the changelog if you want it.

## Supported versions

Before 1.0, only the latest release gets security fixes.

## What counts

- Anything that exposes a session, an auth key, a token, a password or a phone number: in a file,
  a log, a crash report or `inspect/1`.
- A mistake in the encryption, the key exchange or the checks on what the server sends.
- Input from Telegram, a proxy or another user that crashes a client, or makes it use memory without
  a limit.

Bugs in Telegram's own servers or apps go to [Telegram](https://core.telegram.org/bug-bounty).

## If your session leaked

End it at once in a Telegram app, under Settings → Devices. If the bot token leaked, revoke it with
@BotFather. A session that has been ended can't be used again, even by someone with the file and its
key.
