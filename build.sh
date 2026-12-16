#!/bin/sh
set -e
cd "$(dirname "$0")"
A=build/MiniEQ.app/Contents
rm -rf build/MiniEQ.app
mkdir -p $A/MacOS $A/Resources build/AppIcon.iconset
cp src/Info.plist $A/
cp config.json $A/Resources/
clang -fobjc-arc src/icon.m -o build/icon -framework Cocoa
build/icon build/icon.png
for s in 16 32 128 256 512; do
  sips -z $s $s build/icon.png --out build/AppIcon.iconset/icon_${s}x${s}.png >/dev/null
  sips -z $((s*2)) $((s*2)) build/icon.png --out build/AppIcon.iconset/icon_${s}x${s}@2x.png >/dev/null
done
iconutil -c icns build/AppIcon.iconset -o $A/Resources/AppIcon.icns
clang -O2 -fobjc-arc -Wall -mmacosx-version-min=14.4 src/main.m -o $A/MacOS/MiniEQ \
  -framework Cocoa -framework ServiceManagement -framework AVFoundation -framework CoreAudio -framework AudioToolbox -framework Accelerate
codesign --force --sign - build/MiniEQ.app
echo "Built build/MiniEQ.app"
