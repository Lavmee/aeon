#!/bin/bash
# Builds Aeon's plugin for Antigravity Desktop App from this repository and installs it into
# ~/.gemini/config/plugins/aeon, enabling its sidecar in ~/.gemini/config/config.json.
# Run it again after a change to agy-plugin/.
#
#   scripts/install-agy-plugin.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PLUGIN_DIR="$HOME/.gemini/config/plugins/aeon"
CONFIG_FILE="$HOME/.gemini/config/config.json"

command -v tsc >/dev/null || { echo "tsc not found: npm install --global typescript" >&2; exit 1; }
rm -rf "$ROOT/agy-plugin/lib"
tsc -p "$ROOT/agy-plugin"

mkdir -p "$(dirname "$PLUGIN_DIR")"
STAGING="$(dirname "$PLUGIN_DIR")/.aeon.staging"
rm -rf "$STAGING"
mkdir -p "$STAGING"
cp -R "$ROOT/agy-plugin/plugin.json" "$ROOT/agy-plugin/hooks.json" "$ROOT/agy-plugin/sidecars" \
  "$ROOT/agy-plugin/scripts" "$ROOT/agy-plugin/lib" "$STAGING/"
chmod +x "$STAGING/scripts/pre-invocation.sh"
rm -rf "$PLUGIN_DIR"
mv "$STAGING" "$PLUGIN_DIR"

python3 - "$CONFIG_FILE" <<'PY'
import json, os, sys

cfg_path = sys.argv[1]
os.makedirs(os.path.dirname(cfg_path), exist_ok=True)
cfg = {}
if os.path.exists(cfg_path):
    with open(cfg_path, "r", encoding="utf-8") as f:
        cfg = json.load(f)

sidecars = cfg.setdefault("sidecars", {})
entry = sidecars.get("aeon/aeon-agy")
if not isinstance(entry, dict):
    entry = {}
entry["enabled"] = True
sidecars["aeon/aeon-agy"] = entry

plugins = cfg.get("plugins")
if isinstance(plugins, dict) and isinstance(plugins.get("aeon"), dict) and plugins["aeon"].get("enabled") is False:
    plugins["aeon"]["enabled"] = True

tmp = cfg_path + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(cfg, f, indent=2)
    f.write("\n")
os.replace(tmp, cfg_path)
PY

echo "✓ Installed aeon plugin to $PLUGIN_DIR and enabled sidecar aeon/aeon-agy"
