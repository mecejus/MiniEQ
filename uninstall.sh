#!/bin/sh
# Removes MiniEQ. Your settings in ~/Library/Application Support/MiniEQ are kept.
# If it is still listed in System Settings > General > Login Items, remove it there.
pkill -x MiniEQ
rm -rf /Applications/MiniEQ.app
echo "MiniEQ removed."
