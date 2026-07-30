#!/bin/sh
# Must launch via `open` — running the raw binary from a terminal gets TCC-killed
# unless the terminal app itself has Bluetooth permission.
cd "$(dirname "$0")"
mkdir -p Index01Detector.app/Contents/MacOS
swiftc -O main.swift -o Index01Detector.app/Contents/MacOS/index01-detector || exit 1
codesign --force --sign "Apple Development: Eric Migicovsky (53FFXK4V9Z)" Index01Detector.app
pkill -x index01-detector 2>/dev/null
log=$(mktemp /tmp/index01-detector.XXXXXX.log)
trap 'pkill -x index01-detector 2>/dev/null; rm -f "$log"' EXIT INT TERM
open ./Index01Detector.app --stdout "$log" --stderr "$log"
tail -f "$log"
