<img src="docs/icon.png" width="96" alt="">

# MiniEQ

A tiny system-wide equalizer for the Mac menu bar. No audio driver, no account, no settings window: the whole interface is the curve.

![MiniEQ](docs/screenshot.png)

- 10 bands from 32 Hz to 16 kHz, ±24 dB. Drag a point and hear it change; double-click it to reset it to 0.
- A live spectrum of what is playing, after the EQ.
- Follows your output device (speakers, headphones, AirPods).
- Stops when nothing is playing, so your Mac can sleep.

## Install

Needs macOS 14.4 or later and the Xcode Command Line Tools (`xcode-select --install`).

```sh
./build.sh
./install.sh
```

macOS asks for permission to record system audio the first time something plays. That is how MiniEQ receives the sound; it is processed live and never saved or sent anywhere. The app is signed ad hoc, so macOS asks again after every rebuild.

MiniEQ opens at login. Turn that off in System Settings > General > Login Items. Remove the app with `./uninstall.sh`.

## How it works

```
apps -> Core Audio process tap (mutes the original) -> AVAudioUnitEQ -> output device
```

The filter is Apple's `AVAudioUnitEQ`: parametric bands, each 1 octave wide. Everything is in [src/main.m](src/main.m). Settings are in `~/Library/Application Support/MiniEQ/config.json`, which is read when the EQ is switched on.

Things to know:

- There is no limiter. Large boosts can distort loud music; lower the whole curve if you hear that.
- The line connects the points. Neighbouring bands overlap, so the real boost is a little higher than the line where several high points sit together.
- The EQ is stereo: only the first two channels of a device are used.

## Tests

`tests/menu.m` drives the real panel with simulated mouse events and checks the sound that comes out. It uses a throwaway settings folder:

```sh
F="-framework Cocoa -framework ServiceManagement -framework AVFoundation -framework CoreAudio -framework AudioToolbox -framework Accelerate -framework QuartzCore"
clang -w -O2 -fobjc-arc tests/menu.m -o build/menutest $F
mkdir -p "build/home/Library/Application Support/MiniEQ"
cp config.json "build/home/Library/Application Support/MiniEQ/"
CFFIXED_USER_HOME="$PWD/build/home" build/menutest "$PWD/build/panel"
```

`tests/measure.m` measures the EQ curve of a running app by tapping its output while playing a quiet multitone. It has to run from an app bundle that has the audio capture permission.

## License

[MIT](LICENSE)
