#!/bin/sh
# Must launch via `open` — running the raw binary from a terminal gets TCC-killed
# unless the terminal app itself has Bluetooth permission.
cd "$(dirname "$0")"
swiftc -O main.swift -o Index01Detector.app/Contents/MacOS/index01-detector || exit 1
codesign --force --sign - Index01Detector.app
: > /tmp/index01-detector.log
open ./Index01Detector.app --stdout /tmp/index01-detector.log --stderr /tmp/index01-detector.log
tail -f /tmp/index01-detector.log
