#!/bin/sh
# Puts MiniEQ in Applications and opens it.
set -e
cd "$(dirname "$0")"
[ -d build/MiniEQ.app ] || ./build.sh
# Remove the old background-only version
launchctl bootout "gui/$(id -u)/local.minieq" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/local.minieq.plist"
rm -rf "$HOME/Applications/MiniEQ.app"
pkill -x MiniEQ && sleep 1 || true
rm -rf /Applications/MiniEQ.app
cp -R build/MiniEQ.app /Applications/
open /Applications/MiniEQ.app
echo "MiniEQ is in your menu bar."
