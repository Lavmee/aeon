#!/bin/bash
# Installs cc-remoted on a Linux server (Debian, Ubuntu) as a systemd service, from this checkout.
#
#   scripts/install-linux.sh [--name NAME] [--with-mod]
#
#   --name NAME   what the phone calls this server (default: the host name, often a provider's serial)
#   --with-mod    also install the cc-remote mod into Claude Code here, so sessions open in a
#                 terminal on the server (tmux, SSH) take messages, Stop and answers from the phone
#
# Needs Rust (cargo), a C compiler and a logged-in `claude`. As root the service is a system one;
# as another user it is a user service, kept running after logout with `loginctl enable-linger`.
# Run again to update: it rebuilds, reinstalls and restarts.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
NAME=""
WITH_MOD=0
while [ $# -gt 0 ]; do
  case "$1" in
    --name) NAME="$2"; shift 2 ;;
    --with-mod) WITH_MOD=1; shift ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

CLAUDE="$(command -v claude || true)"
[ -z "$CLAUDE" ] && [ -x "$HOME/.local/bin/claude" ] && CLAUDE="$HOME/.local/bin/claude"
if [ -z "$CLAUDE" ]; then
  echo "claude not found: install Claude Code and log in (claude, then /login)" >&2
  exit 1
fi

echo "→ building (release)"
# Gently: a server has other work to do, and a build of all of iroh takes a while.
nice -n 10 cargo build --release --manifest-path "$ROOT/Cargo.toml" -p cc-remoted -p cc-remote

if [ "$(id -u)" = 0 ]; then
  BIN=/usr/local/bin
else
  BIN="$HOME/.local/bin"
fi
mkdir -p "$BIN"
echo "→ installing to $BIN"
install -m 755 "$ROOT/target/release/cc-remoted" "$BIN/cc-remoted.new"
mv -f "$BIN/cc-remoted.new" "$BIN/cc-remoted"
install -m 755 "$ROOT/target/release/cc-remote" "$BIN/cc-remote.new"
mv -f "$BIN/cc-remote.new" "$BIN/cc-remote"

HOME_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/cc-remoted"
mkdir -p "$HOME_DIR"
chmod 700 "$HOME_DIR"
if [ -n "$NAME" ]; then
  printf '%s\n' "$NAME" > "$HOME_DIR/name"
fi

# The service starts Claude, and Claude its tools: it gets the PATH of whoever installs it, not
# systemd's short one, so that git, node and the like are found as in a terminal.
UNIT="[Unit]
Description=Aeon daemon (cc-remoted): Claude Code sessions for the phone
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=$BIN/cc-remoted serve --no-mdns --claude-bin $CLAUDE
Environment=PATH=$PATH
Restart=on-failure
RestartSec=5
# Another daemon already holds the home: restarting won't help.
RestartPreventExitStatus=75
"

if [ "$(id -u)" = 0 ]; then
  printf '%sUser=root\n\n[Install]\nWantedBy=multi-user.target\n' "$UNIT" > /etc/systemd/system/cc-remoted.service
  systemctl daemon-reload
  systemctl enable cc-remoted >/dev/null 2>&1
  systemctl restart cc-remoted
  STATUS="systemctl status cc-remoted · journalctl -u cc-remoted -f"
else
  mkdir -p "$HOME/.config/systemd/user"
  printf '%s\n[Install]\nWantedBy=default.target\n' "$UNIT" > "$HOME/.config/systemd/user/cc-remoted.service"
  systemctl --user daemon-reload
  systemctl --user enable cc-remoted >/dev/null 2>&1
  systemctl --user restart cc-remoted
  loginctl enable-linger "$(id -un)" || echo "  (loginctl enable-linger failed: the service stops at logout until an admin enables it)"
  STATUS="systemctl --user status cc-remoted · journalctl --user -u cc-remoted -f"
fi

if [ "$WITH_MOD" = 1 ]; then
  echo "→ the cc-remote mod for Claude Code"
  "$CLAUDE" plugin marketplace add "$ROOT" >/dev/null 2>&1 || "$CLAUDE" plugin marketplace update cc-remote >/dev/null 2>&1 || true
  "$CLAUDE" plugin install cc-remote@cc-remote || true
fi

sleep 2
echo "✓ cc-remoted is running ($STATUS)"
echo "  Pair a phone: $BIN/cc-remoted pair, then scan the code in Aeon › Подключить ещё Mac или сервер"
