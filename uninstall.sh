#!/bin/bash
# Removes everything Tally put outside this folder. Afterwards, drag this folder to the Trash.
set -uo pipefail
cd "$(dirname "$0")"
node hooks.mjs remove || { echo "Couldn't update ~/.claude/settings.json, so stopping here."; exit 1; }
pkill -f "$PWD/Tally.app/Contents/MacOS/Tally" 2>/dev/null
rm -rf "$(getconf DARWIN_USER_TEMP_DIR)tally"
defaults delete local.tally 2>/dev/null; sleep 1; rm -f "$HOME/Library/Preferences/local.tally.plist"
echo "Tally is uninstalled. You can now drag this folder to the Trash: $PWD"
