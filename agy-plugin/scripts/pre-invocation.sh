#!/bin/sh
# Terminates the active Antigravity turn between model steps when Aeon requested a stop.
set -eu

INPUT=$(cat)
CONV_ID=$(printf '%s' "$INPUT" | sed -n 's/.*"conversationId"[[:space:]]*:[[:space:]]*"\([A-Za-z0-9_-]*\)".*/\1/p' | head -n 1)

if [ -n "$CONV_ID" ]; then
  CANCEL_DIR="${AEON_AGY_CANCEL_DIR:-$HOME/.gemini/antigravity/aeon-agy/cancel}"
  MARKER="$CANCEL_DIR/$CONV_ID"
  if [ -f "$MARKER" ]; then
    rm -f "$MARKER"
    printf '{"injectSteps":[{"errorMessage":{"userMessage":"Stopped from Aeon."}}],"terminationBehavior":"terminate"}\n'
    exit 0
  fi
fi

printf '{}\n'
