#!/bin/sh
# Installs or updates Aeon's daemon from a release on GitHub: on a Mac, Aeon.app (the menu bar app,
# which runs aeond) in /Applications and the aeon mod for Claude Code; on Linux, aeond and the aeon
# CLI with a systemd service. Run it again to update. https://aeon.annexflow.tech/install.sh sends
# to the copy of this script the latest release carries.
#
#   curl -fsSL https://aeon.annexflow.tech/install.sh | sh
#   curl -fsSL https://aeon.annexflow.tech/install.sh | sh -s -- --name Annex --with-mod
#
#   --name NAME        Linux: what the phone calls this server (default: the host name, often a
#                      provider's serial)
#   --with-mod         Linux: also the aeon mod, so that sessions open in a terminal on the server
#                      (tmux, SSH) take messages, Stop and answers from the phone
#   --no-mod           Mac: without the mod, which lets the phone into sessions open in Claude
#   --version vX.Y.Z   that release instead of this script's own
#   --now              restart aeond at once, even while it runs Claude for a phone: those runs
#                      are cut off. Otherwise the script waits for them to end
#   --from DIR         install what DIR holds instead of a release: aeond and aeon on Linux
#                      (scripts/install-linux.sh), Aeon.app on a Mac (scripts/build-app.sh)
#   --mod-source SRC   the mod's marketplace, a folder or owner/repo (default: Lavmee/aeon)
#
# It needs Claude Code's CLI, signed in (`claude`, then /login): on Linux the service runs it, on a
# Mac the mod goes into it. As root on Linux the service is a system one; as another user, a user
# service, kept running after logout with `loginctl enable-linger`. AEON_BASE_URL in place of
# GitHub's address takes a release's files from elsewhere (a mirror, a test).
#
# On a Mac with several users, they share Aeon.app in /Applications: each runs it with a daemon and
# a home of their own, and the user who installed it updates it. Another user replaces it only
# with sudo, which keeps it its owner's; one whose release it already is only restarts their own
# Aeon in it.
#
# Everything happens in main, called on the last line: a download cut short runs nothing.
set -eu

# The release workflow writes its tag here in the copy it attaches to the release, so that the
# script installs the files of its own release.
AEON_RELEASE=latest
REPO=Lavmee/aeon

say() { printf '→ %s\n' "$*"; }
note() { printf '  %s\n' "$*"; }
die() {
  printf '✗ %s\n' "$*" >&2
  exit 1
}

base_url() {
  if [ -n "${AEON_BASE_URL:-}" ]; then
    printf '%s' "$AEON_BASE_URL"
  elif [ "$RELEASE" = latest ]; then
    printf 'https://github.com/%s/releases/latest/download' "$REPO"
  else
    printf 'https://github.com/%s/releases/download/%s' "$REPO" "$RELEASE"
  fi
}

sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d' ' -f1
  else
    shasum -a 256 "$1" | cut -d' ' -f1
  fi
}

# Downloads a file of the release into $TMP and checks it against the release's SHA256SUMS. GitHub
# sends the download on to its storage: the redirects stay on https.
fetch() {
  base=$(base_url)
  if [ ! -f "$TMP/SHA256SUMS" ]; then
    curl -fsSL --proto-redir =https -o "$TMP/SHA256SUMS" "$base/SHA256SUMS" ||
      die "couldn't download $base/SHA256SUMS: is there such a release?"
  fi
  curl -fSL --proto-redir =https --progress-bar -o "$TMP/$1" "$base/$1" || die "couldn't download $base/$1"
  want=$(awk -v f="$1" '$2 == f || $2 == "*" f { print $1 }' "$TMP/SHA256SUMS")
  [ -n "$want" ] || die "$1 isn't in the release's SHA256SUMS"
  [ "$(sha256 "$TMP/$1")" = "$want" ] || die "$1 doesn't match its checksum: run the script again"
}

find_claude() {
  for c in "$(command -v claude 2>/dev/null || true)" "$HOME/.local/bin/claude" "$HOME/.claude/local/claude"; do
    if [ -n "$c" ] && [ -x "$c" ]; then
      printf '%s' "$c"
      return 0
    fi
  done
  return 1
}

# The Claude runs aeond started for a phone are its children, and a restart of the daemon cuts them
# off: wait until there are none. (The daemon's other children, such as `ioreg` for the Mac's idle
# time, don't count.)
wait_idle() {
  [ "$NOW" = 0 ] && [ -n "$1" ] && [ "$1" != 0 ] || return 0
  pgrep -P "$1" -f claude >/dev/null 2>&1 || return 0
  say "aeond is running Claude for a phone: waiting until that ends (--now restarts it anyway)"
  while pgrep -P "$1" -f claude >/dev/null 2>&1; do
    sleep 10
  done
}

install_mod() {
  say "the aeon mod for Claude Code"
  # The mod of the project's earlier name, cc-remote: two mods would both poll the daemon.
  "$1" plugin uninstall cc-remote@cc-remote >/dev/null 2>&1 || true
  "$1" plugin marketplace remove cc-remote >/dev/null 2>&1 || true
  "$1" plugin marketplace add "$MOD_SOURCE" >/dev/null 2>&1 ||
    "$1" plugin marketplace update aeon >/dev/null 2>&1 || true
  if "$1" plugin install aeon@aeon >/dev/null 2>&1; then
    note "sessions started from now on take it; one already open, after /reload-plugins"
  else
    note "it didn't install: try $1 plugin install aeon@aeon"
  fi
}

# The version an Aeon.app says it is; nothing when it says none.
app_version() {
  /usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$1/Contents/Info.plist" 2>/dev/null || true
}

# Whether this user may take the app out of /Applications: remove it from there, and what each
# folder in it holds. `test -w` asks the system, which knows access lists and read-only volumes.
replaceable() {
  [ -w /Applications ] && find "$1" -type d -exec sh -c 'for d; do [ -w "$d" ] || exit 1; done' sh {} +
}

# Whether another user of this Mac runs Aeon.
others_run() {
  ps -axo uid=,ucomm= | awk -v me="$(id -u)" '$1 != me && $2 == "AeonMenu" { found = 1 } END { exit !found }'
}

on_mac() {
  [ "$(sw_vers -productVersion | cut -d. -f1)" -ge 14 ] || die "Aeon needs macOS 14 or later"
  if [ -n "$FROM" ]; then
    app="$FROM/Aeon.app"
  else
    say "downloading Aeon.app ($RELEASE)"
    fetch Aeon-macos.zip
    ditto -x -k "$TMP/Aeon-macos.zip" "$TMP"
    app="$TMP/Aeon.app"
  fi
  [ -x "$app/Contents/MacOS/AeonMenu" ] || die "$app isn't Aeon's menu bar app"

  # Decided before anything stops: an app this user can't replace leaves their Aeon running.
  # Another user's app takes sudo, which needs a terminal to ask for the password; when it is
  # already this release, it is used as it is. A build from --from may differ from the release of
  # its version, so it always goes in.
  dest=/Applications/Aeon.app
  replace=1
  if [ ! -e "$dest" ]; then
    [ -w /Applications ] || sudo=sudo
  elif ! replaceable "$dest"; then
    owner=$(stat -f %Su "$dest")
    has=$(app_version "$dest")
    if [ -w /Applications ]; then
      why="Aeon.app in /Applications is $owner's"
    else
      why="only an administrator may change /Applications"
    fi
    if [ -z "$FROM" ] && [ -n "$has" ] && [ "$has" = "$(app_version "$app")" ]; then
      replace=0
      note "$why, and it is already $has: this user's Aeon runs it as it is"
    elif (: </dev/tty) 2>/dev/null; then
      sudo=sudo
      note "$why: sudo asks for an administrator's password to replace it"
    else
      die "$why: run this script in a terminal, where sudo can ask for an administrator's password"
    fi
  fi
  if [ -n "$sudo" ]; then
    sudo -v || die "sudo didn't allow it: Aeon.app is left as it is"
  fi

  # The app runs the daemon as its child and takes it along when it quits. Asked to quit, it
  # doesn't: it is stopped with TERM. When the daemon updates itself, this script is its child, and
  # the Mac's pgrep leaves out its own ancestors unless given -a: without it, neither the app nor
  # the daemon would be found, and the old app would go on running. Only this user's Aeon: another
  # user's can't be stopped from here, nor should this wait for its runs of Claude.
  menu=$(pgrep -u "$(id -u)" -a -x AeonMenu | head -1 || true)
  if [ -n "$menu" ]; then
    wait_idle "$(pgrep -a -P "$menu" -x aeond | head -1 || true)"
    say "closing Aeon"
    kill -TERM "$menu" 2>/dev/null || true
    i=0
    while kill -0 "$menu" 2>/dev/null && [ "$i" -lt 50 ]; do
      sleep 0.2
      i=$((i + 1))
    done
  fi

  if [ "$replace" = 1 ]; then
    say "installing to /Applications"
    $sudo rm -rf "$dest.new"
    STAGED="$dest.new"
    $sudo ditto "$app" "$STAGED"
    # Through sudo the app stays its owner's, so that their own Aeon still updates it.
    if [ -n "$sudo" ] && [ -e "$dest" ]; then
      $sudo chown -R "$(stat -f %u:%g "$dest")" "$STAGED"
    fi
    $sudo rm -rf "$dest"
    $sudo mv "$STAGED" "$dest"
    STAGED=""
    if others_run; then
      note "other users of this Mac keep the Aeon they run until it updates itself or they reopen it"
    fi
  fi
  open "$dest"

  if [ "$NO_MOD" = 0 ]; then
    if claude=$(find_claude); then
      install_mod "$claude"
    else
      note "Claude Code's CLI isn't here, so the mod isn't either: after installing it, run this again"
    fi
  fi

  echo "✓ Aeon is in the menu bar: Pair a Phone… there, then scan the code in the Aeon app"
}

# systemctl for the system's service as root, for the user's own otherwise.
ctl() {
  if [ "$(id -u)" = 0 ]; then
    systemctl "$@"
  else
    systemctl --user "$@"
  fi
}

on_linux() {
  command -v systemctl >/dev/null 2>&1 || die "aeond runs as a systemd service, and there is no systemctl here"
  claude=$(find_claude) || die "claude not found: install Claude Code and sign in (claude, then /login)"
  if [ -n "$FROM" ]; then
    src=$FROM
  else
    case "$(uname -m)" in
      x86_64 | amd64) arch=x86_64 ;;
      aarch64 | arm64) arch=aarch64 ;;
      *) die "there is no build for $(uname -m): build it from the repository with scripts/install-linux.sh" ;;
    esac
    say "downloading aeond ($RELEASE)"
    fetch "aeond-$arch-linux.tar.gz"
    tar -xzf "$TMP/aeond-$arch-linux.tar.gz" -C "$TMP"
    src=$TMP
  fi
  [ -x "$src/aeond" ] && [ -x "$src/aeon" ] || die "$src has no aeond and aeon"

  if [ "$(id -u)" = 0 ]; then
    bin=/usr/local/bin
    units=/etc/systemd/system
  else
    bin="$HOME/.local/bin"
    units="$HOME/.config/systemd/user"
  fi
  config="${XDG_CONFIG_HOME:-$HOME/.config}"

  # Until 2026-11-27 the daemon was cc-remoted: its service goes, and its home becomes aeond's, key
  # and all (the key is the id phones know this server by).
  if [ -f "$units/cc-remoted.service" ]; then
    say "retiring cc-remoted"
    ctl disable --now cc-remoted >/dev/null 2>&1 || true
    rm -f "$units/cc-remoted.service"
    ctl daemon-reload
  fi
  rm -f "$bin/cc-remoted" "$bin/cc-remote"
  if [ -d "$config/cc-remoted" ] && [ ! -e "$config/aeond" ]; then
    mv "$config/cc-remoted" "$config/aeond"
  fi

  wait_idle "$(ctl show -p MainPID --value aeond 2>/dev/null || true)"

  say "installing to $bin"
  mkdir -p "$bin"
  for b in aeond aeon; do
    install -m 755 "$src/$b" "$bin/$b.new"
    mv -f "$bin/$b.new" "$bin/$b"
  done

  mkdir -p "$config/aeond"
  chmod 700 "$config/aeond"
  if [ -n "$NAME" ]; then
    printf '%s\n' "$NAME" >"$config/aeond/name"
  fi

  # The service starts Claude, and Claude its tools: it gets the PATH of whoever installs it, not
  # systemd's short one, so that git, node and the like are found as in a terminal.
  mkdir -p "$units"
  {
    printf '[Unit]\nDescription=Aeon daemon (aeond): Claude Code sessions for the phone\n'
    printf 'After=network-online.target\nWants=network-online.target\n\n[Service]\n'
    printf 'ExecStart=%s/aeond serve --no-mdns --claude-bin %s\n' "$bin" "$claude"
    printf 'Environment=PATH=%s\nRestart=on-failure\nRestartSec=5\n' "$PATH"
    printf '# Another daemon already holds the home: restarting won'"'"'t help.\n'
    printf 'RestartPreventExitStatus=75\n'
    if [ "$(id -u)" = 0 ]; then
      printf 'User=root\n\n[Install]\nWantedBy=multi-user.target\n'
    else
      printf '\n[Install]\nWantedBy=default.target\n'
    fi
  } >"$units/aeond.service"
  ctl daemon-reload
  ctl enable aeond >/dev/null 2>&1
  ctl restart aeond
  if [ "$(id -u)" = 0 ]; then
    status="systemctl status aeond · journalctl -u aeond -f"
  else
    loginctl enable-linger "$(id -un)" ||
      note "loginctl enable-linger failed: the service stops at logout until an admin enables it"
    status="systemctl --user status aeond · journalctl --user -u aeond -f"
  fi

  if [ "$WITH_MOD" = 1 ]; then
    install_mod "$claude"
  fi

  sleep 2
  echo "✓ aeond is running ($status)"
  note "Pair a phone: $bin/aeond pair, then scan the code in Aeon › Connect a Mac or Server"
}

main() {
  RELEASE=$AEON_RELEASE
  NAME=""
  WITH_MOD=0
  NO_MOD=0
  NOW=0
  FROM=""
  MOD_SOURCE=$REPO
  while [ $# -gt 0 ]; do
    case "$1" in
      --name | --version | --from | --mod-source)
        [ $# -ge 2 ] || die "$1 needs a value"
        case "$1" in
          --name) NAME=$2 ;;
          --version) RELEASE=$2 ;;
          --from) FROM=$2 ;;
          --mod-source) MOD_SOURCE=$2 ;;
        esac
        shift 2
        ;;
      --with-mod) WITH_MOD=1 && shift ;;
      --no-mod) NO_MOD=1 && shift ;;
      --now) NOW=1 && shift ;;
      *) die "unknown option: $1 (the options are at the top of the script)" ;;
    esac
  done

  TMP=$(mktemp -d)
  # A copy of the app not yet in place (on a Mac), and how to remove it.
  STAGED=""
  sudo=""
  trap 'rm -rf "$TMP"; [ -z "$STAGED" ] || [ ! -e "$STAGED" ] || $sudo rm -rf "$STAGED"' EXIT
  trap 'exit 130' INT TERM
  case "$(uname -s)" in
    Darwin) on_mac ;;
    Linux) on_linux ;;
    *) die "Aeon's daemon runs on macOS and Linux" ;;
  esac
}

main "$@"
