#!/bin/bash
# Makes this Linux server the GitHub Actions runner that checks the Rust workspace and the docs
# (.github/workflows/ci.yml, docs.yml): rustfmt, clippy, the tests, rustdoc, cargo-deny and the
# docs' links, on Linux, where code under cfg(target_os = "linux") builds.
#
#   sudo scripts/setup-linux-runner.sh [--token TOKEN] [--name NAME] [--reconfigure]
#
#   --token TOKEN   a registration token: Lavmee/aeon › Settings › Actions › Runners › New
#                   self-hosted runner shows one, good for an hour. With `gh` logged in for root it
#                   is fetched by itself.
#   --name NAME     what GitHub calls this runner (default: the server's name)
#   --reconfigure   register again, e.g. after the runner was removed on GitHub
#
# The runner is a systemd service of a user of its own, aeon-runner, with its own Rust (rustup in
# its home). It is kept out of the docker group, which is as much as root on this server, next to
# the relay's keys and aeond's home: CI builds the relay's image on GitHub's runner. The runner
# takes jobs of this repository only, and the workflows skip pull requests from forks; what keeps a
# fork's own copy of the workflows off it is the approval of outside contributors' runs (the release
# skill, "Going public"). The service runs niced, with a low CPU and I/O weight and its memory capped, so that a
# build doesn't starve the server's other work. Run it again any time: it only fixes what is missing.
set -euo pipefail

REPO=Lavmee/aeon
LABEL=aeon-linux
USER_NAME=aeon-runner
HOME_DIR=/var/lib/aeon-runner
DIR=/opt/aeon-runner
NAME="$(hostname -s)"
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
die() { printf '✗ %s\n' "$*" >&2; exit 1; }
as_runner() { runuser -u "$USER_NAME" -- env HOME="$HOME_DIR" PATH="$HOME_DIR/.cargo/bin:/usr/local/bin:/usr/bin:/bin" "$@"; }

[ "$(uname -s)" = Linux ] || die "this is for Linux"
[ "$(id -u)" = 0 ] || die "run it with sudo: it adds a user and a systemd service"
[ "$(uname -m)" = x86_64 ] || die "only x86_64 for now (uname -m says $(uname -m))"
for tool in curl tar git cc python3 systemctl; do
  command -v "$tool" >/dev/null || die "$tool is missing"
done

if ! id "$USER_NAME" >/dev/null 2>&1; then
  say "the user $USER_NAME"
  useradd --system --create-home --home-dir "$HOME_DIR" --shell /bin/bash "$USER_NAME"
fi
if id -nG "$USER_NAME" | grep -qw docker; then
  say "$USER_NAME out of the docker group"
  gpasswd -d "$USER_NAME" docker >/dev/null
fi

if [ ! -x "$HOME_DIR/.cargo/bin/rustup" ]; then
  say "rustup for $USER_NAME (the toolchain itself comes from rust-toolchain.toml in the jobs)"
  TMP="$(mktemp -d)"
  BASE=https://static.rust-lang.org/rustup/dist/x86_64-unknown-linux-gnu/rustup-init
  curl -fsSL -o "$TMP/rustup-init" "$BASE"
  echo "$(curl -fsSL "$BASE.sha256" | cut -d' ' -f1)  $TMP/rustup-init" | sha256sum -c - >/dev/null \
    || die "rustup-init doesn't match its checksum"
  chmod 755 "$TMP" "$TMP/rustup-init"
  as_runner "$TMP/rustup-init" -y --no-modify-path --profile minimal --default-toolchain none >/dev/null
  rm -rf "$TMP"
fi

mkdir -p "$DIR"
chown "$USER_NAME:" "$DIR"
cd "$DIR"

if [ ! -x ./config.sh ]; then
  say "downloading the runner"
  RELEASE="$(curl -fsSL https://api.github.com/repos/actions/runner/releases/latest)"
  VERSION="$(printf '%s' "$RELEASE" | grep -o '"tag_name": *"v[0-9.]*"' | grep -o '[0-9][0-9.]*')"
  # The release notes carry each package's checksum: a download that doesn't match goes no further.
  SHA="$(printf '%s' "$RELEASE" | grep -o "BEGIN SHA linux-x64 -->[0-9a-f]*" | grep -o '[0-9a-f]\{64\}')"
  [ -n "$VERSION" ] && [ -n "$SHA" ] || die "couldn't read the runner's latest release: github.com/actions/runner/releases"
  as_runner curl -fsSL -o runner.tar.gz \
    "https://github.com/actions/runner/releases/download/v$VERSION/actions-runner-linux-x64-$VERSION.tar.gz"
  echo "$SHA  runner.tar.gz" | sha256sum -c - >/dev/null || die "the download doesn't match its checksum"
  as_runner tar xzf runner.tar.gz
  rm runner.tar.gz
  echo "  version $VERSION"
  ./bin/installdependencies.sh >/dev/null
fi

UNIT="$(systemctl list-unit-files --no-legend 'actions.runner.*' | awk '{print $1}' | grep -i aeon | head -1 || true)"
if [ "$RECONFIGURE" = 1 ] && [ -f .runner ]; then
  say "registering again"
  if [ -n "$UNIT" ]; then
    ./svc.sh stop >/dev/null 2>&1 || true
    ./svc.sh uninstall >/dev/null 2>&1 || true
    UNIT=""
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
  # The jobs get the PATH the runner is configured with: the runner user's cargo comes first.
  as_runner ./config.sh --unattended --replace --url "https://github.com/$REPO" --token "$TOKEN" \
    --name "$NAME" --labels "$LABEL" --work _work >/dev/null
else
  as_runner ./env.sh >/dev/null
fi

if [ -z "$UNIT" ]; then
  say "the systemd service"
  ./svc.sh install "$USER_NAME" >/dev/null
  UNIT="$(systemctl list-unit-files --no-legend 'actions.runner.*' | awk '{print $1}' | grep -i aeon | head -1)"
fi
mkdir -p "/etc/systemd/system/$UNIT.d"
cat > "/etc/systemd/system/$UNIT.d/limits.conf" <<'EOF'
# Builds yield to the server's own work (the push relay, aeond, the sites), and a build that
# runs out of memory is stopped within this service rather than anything else being.
[Service]
Nice=10
CPUWeight=20
IOWeight=20
MemoryHigh=1800M
MemoryMax=2200M
EOF
systemctl daemon-reload
systemctl restart "$UNIT"
systemctl is-active "$UNIT" >/dev/null || die "the service didn't start: journalctl -u $UNIT"

echo
echo "✓ The runner is up: github.com/$REPO/settings/actions/runners shows $NAME as Idle."
echo "  Its service is $UNIT; its jobs run in $DIR/_work as $USER_NAME."
