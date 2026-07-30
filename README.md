# index01-detector

Mac menu bar app that turns the Index 01 ring's button into a push-to-talk key for
[Wispr Flow](https://wisprflow.ai) (or anything with a hold-to-dictate hotkey). It watches
the ring's BLE advertising packets — no pairing, no connection — and mirrors button state
onto a synthetic keypress.

Only works while the ring is **not connected** to the phone app (the ring stops
advertising when connected).

## Gestures

- **Hold** — push-to-talk: trigger key held while you hold the ring button.
- **Double-click** (click, short pause, click) — latch: trigger key stays held hands-free (🔒 icon).
- **Any press while latched** — releases the latch.

## Build & run

```sh
./run.sh
```

Or grab a built `Index01Detector.app` and just open it. First launch: approve the
Bluetooth prompt, grant Accessibility (System Settings → Privacy & Security), relaunch.

Menu bar: pick a trigger key (fn/F13–F15 or record your own to match your Wispr Flow
hotkey), toggle Start at Login, and see permission status. "How to Use…" has the full guide.

## Notes

- Detection is BLE-based: ~½–1 s latency, occasionally more at long range.
- The double-click needs a small beat between clicks — that's when the ring broadcasts
  its release.
- "Release Trigger Key" in the menu is the escape hatch if the key ever sticks.
