#!/bin/bash
# Makes this Mac the GitHub Actions runner that builds Aeon for iOS (.github/workflows/ios.yml):
# the core and its tests on the simulator, the app, and later archives for TestFlight.
#
#   scripts/setup-mac-runner.sh [--token TOKEN] [--name NAME] [--reconfigure]
#
#   --token TOKEN   a registration token: Lavmee/aeon › Settings › Actions › Runners › New
#                   self-hosted runner shows one, good for an hour. With `gh` logged in here it
#                   is fetched by itself.
#   --name NAME     what GitHub calls this runner (default: the Mac's name)
#   --reconfigure   register again, e.g. after the runner was removed on GitHub
#
# It runs as you, in your login session, as a LaunchAgent with your login keychain: the signing
# identities and git's password for GitHub are there, and the simulator needs a GUI session, which
# a LaunchDaemon has neither of. So it
# starts when you log in; to come back after a restart with nobody at the Mac, turn on automatic
# login (the script says how at the end). Run it again any time: it only fixes what is missing.
set -euo pipefail

REPO=Lavmee/aeon
LABEL=aeon-ios
DIR="$HOME/actions-runner-aeon"
NAME="$(scutil --get LocalHostName 2>/dev/null || hostname -s)"
TOKEN=""
RECONFIGURE=0
while [ $# -gt 0 ]; do
  case "$1" in
    --token) TOKEN="$2"; shift 2 ;;
    --name) NAME="$2"; shift 2 ;;
    --reconfigure) RECONFIGURE=1; shift ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

say() { printf '→ %s\n' "$*"; }
warn() { printf '! %s\n' "$*" >&2; }
die() { printf '✗ %s\n' "$*" >&2; exit 1; }

[ "$(uname -s)" = Darwin ] || die "this is for macOS"
[ "$(id -u)" != 0 ] || die "run it as yourself, not with sudo: the runner needs your keychain and session"

# The jobs get the PATH the runner is configured with: cargo and Homebrew must be on it.
for d in /usr/local/bin /opt/homebrew/bin "$HOME/.cargo/bin"; do
  if [ -d "$d" ] && [[ ":$PATH:" != *":$d:"* ]]; then PATH="$d:$PATH"; fi
done
export PATH

say "Xcode"
xcode-select -p 2>/dev/null | grep -q '\.app/' || die "point the tools at Xcode: sudo xcode-select -s /Applications/Xcode.app"
xcodebuild -license check >/dev/null 2>&1 || die "accept Xcode's license: sudo xcodebuild -license accept"
xcodebuild -checkFirstLaunchStatus >/dev/null 2>&1 || die "finish Xcode's setup: sudo xcodebuild -runFirstLaunch"
xcodebuild -version | head -1
if ! xcrun simctl list devices available | grep -q "iPhone 17 Pro ("; then
  warn "no iPhone 17 Pro simulator: Xcode › Settings › Components, the iOS platform (the tests run on it)"
fi

say "Rust"
command -v rustup >/dev/null || die "install Rust (https://rustup.rs), then run this again"
rustup target add aarch64-apple-ios aarch64-apple-ios-sim >/dev/null
cargo --version

say "the chat SDK (a private repository)"
if ! GIT_TERMINAL_PROMPT=0 git ls-remote https://github.com/Foresko/ForeskoChatSDK.git HEAD >/dev/null 2>&1; then
  warn "git here can't read Foresko/ForeskoChatSDK: log in once (gh auth login, then gh auth setup-git) or open the project in Xcode with your GitHub account"
fi

mkdir -p "$DIR"
cd "$DIR"

if [ ! -x ./config.sh ]; then
  case "$(uname -m)" in
    arm64) ARCH=arm64 ;;
    x86_64) ARCH=x64 ;;
    *) die "unknown CPU $(uname -m)" ;;
  esac
  say "downloading the runner"
  RELEASE="$(curl -fsSL https://api.github.com/repos/actions/runner/releases/latest)"
  VERSION="$(printf '%s' "$RELEASE" | grep -o '"tag_name": *"v[0-9.]*"' | grep -o '[0-9][0-9.]*')"
  # The release notes carry each package's checksum: a download that doesn't match goes no further.
  SHA="$(printf '%s' "$RELEASE" | grep -o "BEGIN SHA osx-$ARCH -->[0-9a-f]*" | grep -o '[0-9a-f]\{64\}')"
  [ -n "$VERSION" ] && [ -n "$SHA" ] || die "couldn't read the runner's latest release: github.com/actions/runner/releases"
  curl -fsSL -o runner.tar.gz "https://github.com/actions/runner/releases/download/v$VERSION/actions-runner-osx-$ARCH-$VERSION.tar.gz"
  echo "$SHA  runner.tar.gz" | shasum -a 256 -c - >/dev/null || die "the download doesn't match its checksum"
  tar xzf runner.tar.gz
  rm runner.tar.gz
  echo "  version $VERSION"
fi

PLIST="$(ls "$HOME"/Library/LaunchAgents/actions.runner.*aeon*.plist 2>/dev/null | head -1 || true)"
if [ "$RECONFIGURE" = 1 ] && [ -f .runner ]; then
  say "registering again"
  if [ -n "$PLIST" ]; then
    ./svc.sh stop >/dev/null 2>&1 || true
    ./svc.sh uninstall >/dev/null 2>&1 || true
    PLIST=""
  fi
  # --replace takes this name over on GitHub; here the old registration just goes.
  rm -f .runner .credentials .credentials_rsaparams
fi

if [ ! -f .runner ]; then
  if [ -z "$TOKEN" ] && command -v gh >/dev/null && gh auth status >/dev/null 2>&1; then
    TOKEN="$(gh api -X POST "repos/$REPO/actions/runners/registration-token" --jq .token)"
  fi
  [ -n "$TOKEN" ] || die "no token: copy it from github.com/$REPO/settings/actions/runners/new and run with --token TOKEN"
  say "registering as $NAME"
  ./config.sh --unattended --replace --url "https://github.com/$REPO" --token "$TOKEN" \
    --name "$NAME" --labels "$LABEL" --work _work
else
  # The jobs' PATH: what it is now, toolchains installed since included.
  ./env.sh >/dev/null
fi

if [ -z "$PLIST" ]; then
  say "starting at login (LaunchAgent)"
  ./svc.sh install >/dev/null
  PLIST="$(ls "$HOME"/Library/LaunchAgents/actions.runner.*aeon*.plist 2>/dev/null | head -1 || true)"
fi
# The runner's own plist gives it a security session of its own, without your login keychain:
# git's password for GitHub (the chat SDK is private) and the signing identities are there.
if [ -n "$PLIST" ] && [ "$(/usr/libexec/PlistBuddy -c 'Print :SessionCreate' "$PLIST" 2>/dev/null)" = true ]; then
  say "letting the runner use your login keychain"
  plutil -replace SessionCreate -bool NO "$PLIST"
  ./svc.sh stop >/dev/null 2>&1 || true
fi
./svc.sh start >/dev/null 2>&1 || true
./svc.sh status | grep -iE 'started|running|stopped|not' | head -2 || true

echo
echo "✓ The runner is up: github.com/$REPO/settings/actions/runners shows $NAME as Idle."
echo
echo "To have it back after a restart without anyone at the Mac:"
if [ "$(fdesetup isactive 2>/dev/null || true)" = true ]; then
  echo "  · FileVault is on, so macOS won't log in by itself: after a restart, log in once."
else
  AUTO="$(defaults read /Library/Preferences/com.apple.loginwindow autoLoginUser 2>/dev/null || true)"
  if [ "$AUTO" = "$(id -un)" ]; then
    echo "  · automatic login is on for $(id -un): nothing to do."
  else
    echo "  · System Settings › Users & Groups › Automatically log in as: $(id -un)"
  fi
fi
if pmset -g | grep -qE '^ *sleep +[1-9]'; then
  echo "  · the Mac sleeps when idle, and a sleeping runner takes no jobs: System Settings ›"
  echo "    Energy › Prevent automatic sleeping when the display is off (or: sudo pmset -c sleep 0)"
fi
echo "The first archive for TestFlight may ask to use your signing key: Always Allow."
