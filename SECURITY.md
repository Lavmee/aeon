# Security

Aeon lets a phone drive Claude Code on a computer, so a hole in it can be a way into that
computer. Reports are welcome and taken seriously.

## Reporting a vulnerability

Report it privately: the repository's Security tab › "Report a vulnerability". Please don't open a
public issue for it. Say what an attacker can do, against which part, and how to reproduce it; a
proof of concept helps.

You get an answer within a few days. Once a fix is out, the advisory is published, with credit to
you if you want it.

## What is in scope

- `aeond`, the daemon: pairing, the `aeon/0` protocol over iroh, the bridge to the mod
  (`bridge.sock`), the runs of Claude it starts, the files it reads and writes.
- The `aeon` mod for Claude Code (`plugin/`).
- The iOS app, its notification service extension, and the menu bar app.
- The push relay `aeon-push`, its API and sealing (`proto/src/push.rs`), and the relay the
  official app uses, `push.aeon.annexflow.tech`.

The supported versions are `main`, the latest App Store and TestFlight builds, and the daemon built
from `main`.

## What is not

- A phone paired with a computer controls its Claude sessions: that is what Aeon is for. Pairing
  itself, and anything that gets a device paired without the code shown on the computer, is in
  scope.
- Claude Code itself: report to Anthropic.
- ForeskoChatSDK, the closed chat of the official build: report the issue here, and it is passed on.

How Aeon protects the computer and the phone is in [README.md](README.md), "Security" and "Push
relay".
