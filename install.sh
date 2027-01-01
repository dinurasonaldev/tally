#!/bin/bash
# Builds Tally and adds its hooks. Safe to run again after changing the code.
set -euo pipefail
cd "$(dirname "$0")"
NODE="$(command -v node)" || { echo "Node.js is needed: https://nodejs.org"; exit 1; }
./build.sh
pkill -f "$PWD/Tally.app/Contents/MacOS/Tally" 2>/dev/null || true
TALLY_NODE="$NODE" node hooks.mjs add
open -g "$PWD/Tally.app"
echo "Done. Tally opens by itself when you use Claude Code inside $(dirname "$PWD")."
