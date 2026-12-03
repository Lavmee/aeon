#!/bin/bash
# Builds Aeon's plugin for DeepSeek Harness from this repository and adds it to the DSH app's
# profile, as the Aeon menu does with the plugin it carries. DSH takes plugins only while it is
# closed; open it again afterwards. Run it again after a change to dsh-plugin/.
#
#   scripts/install-dsh-plugin.sh
#
# DSH_APP: the DeepSeek Harness app, where macOS doesn't find it by itself.
# DSH_HOME: DSH's home (~/.dsh by default), passed on to DSH as it is.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUNDLE_ID=com.deepseek.dsh

APP="${DSH_APP:-$(mdfind "kMDItemCFBundleIdentifier == '$BUNDLE_ID'" | head -1)}"
[ -n "$APP" ] && [ -d "$APP" ] || { echo "DeepSeek Harness isn't installed" >&2; exit 1; }
CLI="$APP/Contents/Resources/runtime/cli/bin/dsh"
[ -x "$CLI" ] || { echo "no CLI in $APP" >&2; exit 1; }

# Asked of the app itself: `application id` doesn't launch it, and a DSH run as Node (a host of
# one's own, a CLI) isn't the app.
if [ "$(osascript -e "application id \"$BUNDLE_ID\" is running")" = true ]; then
  echo "Quit DeepSeek Harness first: it takes plugins only while closed" >&2
  exit 1
fi

command -v tsc >/dev/null || { echo "tsc not found: npm install --global typescript" >&2; exit 1; }
rm -rf "$ROOT/dsh-plugin/lib"
tsc -p "$ROOT/dsh-plugin"

# pnpm copies the package's files (package.json's `files`) into the profile, and DSH lists the
# bundle there.
"$CLI" plugin --profile desktop add "file:$ROOT/dsh-plugin"
