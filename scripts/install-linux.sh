#!/bin/bash
# Builds aeond and the aeon CLI from this checkout and installs them on a Linux server (Debian,
# Ubuntu) as a systemd service, as scripts/install.sh does with a release's binaries: the
# installing is that script's, and its options pass through.
#
#   scripts/install-linux.sh [--name NAME] [--with-mod] [--now]
#
#   --name NAME   what the phone calls this server (default: the host name, often a provider's serial)
#   --with-mod    also install the aeon mod into Claude Code here, from this checkout, so sessions
#                 open in a terminal on the server (tmux, SSH) take messages, Stop and answers from
#                 the phone
#   --now         restart aeond even while it runs Claude for a phone (otherwise it waits)
#
# Needs Rust (cargo), a C compiler and a logged-in `claude`. Run again to update: it rebuilds,
# reinstalls and restarts.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

# Before the build, which takes a while: install.sh would stop here only after it.
command -v claude >/dev/null || [ -x "$HOME/.local/bin/claude" ] || [ -x "$HOME/.claude/local/claude" ] || {
  echo "claude not found: install Claude Code and log in (claude, then /login)" >&2
  exit 1
}

echo "→ building (release)"
# Gently: a server has other work to do, and a build of all of iroh takes a while.
nice -n 10 cargo build --release --locked --manifest-path "$ROOT/Cargo.toml" -p aeond -p aeon

exec "$ROOT/scripts/install.sh" --from "$ROOT/target/release" --mod-source "$ROOT" "$@"
