#!/bin/bash
# Installs aeond on a Linux server (Debian, Ubuntu) as a systemd service, from this checkout.
#
#   scripts/install-linux.sh [--name NAME] [--with-mod]
#
#   --name NAME   what the phone calls this server (default: the host name, often a provider's serial)
#   --with-mod    also install the aeon mod into Claude Code here, so sessions open in a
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
nice -n 10 cargo build --release --manifest-path "$ROOT/Cargo.toml" -p aeond -p aeon

if [ "$(id -u)" = 0 ]; then
  BIN=/usr/local/bin
else
  BIN="$HOME/.local/bin"
fi
mkdir -p "$BIN"

# Until 2026-11-27 it was cc-remoted: its service goes, and its home becomes this one, key and all
# (the key is the id phones know this server by).
OLD_HOME="${XDG_CONFIG_HOME:-$HOME/.config}/cc-remoted"
if [ "$(id -u)" = 0 ] && [ -f /etc/systemd/system/cc-remoted.service ]; then
  echo "→ retiring cc-remoted"
  systemctl disable --now cc-remoted >/dev/null 2>&1 || true
  rm -f /etc/systemd/system/cc-remoted.service
  systemctl daemon-reload
elif [ -f "$HOME/.config/systemd/user/cc-remoted.service" ]; then
  echo "→ retiring cc-remoted"
  systemctl --user disable --now cc-remoted >/dev/null 2>&1 || true
  rm -f "$HOME/.config/systemd/user/cc-remoted.service"
  systemctl --user daemon-reload
fi
rm -f "$BIN/cc-remoted" "$BIN/cc-remote"
if [ -d "$OLD_HOME" ] && [ ! -e "${XDG_CONFIG_HOME:-$HOME/.config}/aeond" ]; then
  mv "$OLD_HOME" "${XDG_CONFIG_HOME:-$HOME/.config}/aeond"
fi

echo "→ installing to $BIN"
install -m 755 "$ROOT/target/release/aeond" "$BIN/aeond.new"
mv -f "$BIN/aeond.new" "$BIN/aeond"
install -m 755 "$ROOT/target/release/aeon" "$BIN/aeon.new"
mv -f "$BIN/aeon.new" "$BIN/aeon"

HOME_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/aeond"
mkdir -p "$HOME_DIR"
chmod 700 "$HOME_DIR"
if [ -n "$NAME" ]; then
  printf '%s\n' "$NAME" > "$HOME_DIR/name"
fi

# The service starts Claude, and Claude its tools: it gets the PATH of whoever installs it, not
# systemd's short one, so that git, node and the like are found as in a terminal.
UNIT="[Unit]
Description=Aeon daemon (aeond): Claude Code sessions for the phone
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=$BIN/aeond serve --no-mdns --claude-bin $CLAUDE
Environment=PATH=$PATH
Restart=on-failure
RestartSec=5
# Another daemon already holds the home: restarting won't help.
RestartPreventExitStatus=75
"

if [ "$(id -u)" = 0 ]; then
  printf '%sUser=root\n\n[Install]\nWantedBy=multi-user.target\n' "$UNIT" > /etc/systemd/system/aeond.service
  systemctl daemon-reload
  systemctl enable aeond >/dev/null 2>&1
  systemctl restart aeond
  STATUS="systemctl status aeond · journalctl -u aeond -f"
else
  mkdir -p "$HOME/.config/systemd/user"
  printf '%s\n[Install]\nWantedBy=default.target\n' "$UNIT" > "$HOME/.config/systemd/user/aeond.service"
  systemctl --user daemon-reload
  systemctl --user enable aeond >/dev/null 2>&1
  systemctl --user restart aeond
  loginctl enable-linger "$(id -un)" || echo "  (loginctl enable-linger failed: the service stops at logout until an admin enables it)"
  STATUS="systemctl --user status aeond · journalctl --user -u aeond -f"
fi

if [ "$WITH_MOD" = 1 ]; then
  echo "→ the aeon mod for Claude Code"
  # The mod of before, cc-remote: two would both poll the daemon.
  "$CLAUDE" plugin uninstall cc-remote@cc-remote >/dev/null 2>&1 || true
  "$CLAUDE" plugin marketplace remove cc-remote >/dev/null 2>&1 || true
  "$CLAUDE" plugin marketplace add "$ROOT" >/dev/null 2>&1 || "$CLAUDE" plugin marketplace update aeon >/dev/null 2>&1 || true
  "$CLAUDE" plugin install aeon@aeon || true
fi

sleep 2
echo "✓ aeond is running ($STATUS)"
echo "  Pair a phone: $BIN/aeond pair, then scan the code in Aeon › Подключить ещё Mac или сервер"
