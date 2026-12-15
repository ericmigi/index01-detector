# index01-detector

Mac menu bar app that turns the Index 01 ring's button into a push-to-talk key for
[Wispr Flow](https://wisprflow.ai) (or anything with a hold-to-dictate hotkey). It watches
the ring's BLE advertising packets — no pairing, no connection — and mirrors button state
onto a synthetic keypress.

Works while the ring is paired with the phone app. The ring doesn't advertise while
a Bluetooth link to the phone is open, but the phone only opens one briefly to
collect a recording. If that happens in the middle of a hold, the trigger key is
released after 2 s without adverts.

## Gestures

- **Hold** — push-to-talk: trigger key held while you hold the ring button.
- **Double-click** (click, short pause, click) — latch: trigger key stays held hands-free (🔒 icon).
- **Any press while latched** — releases the latch.

## Tap-to-Toggle mode (optional)

For apps whose hotkey toggles dictation on a single keypress rather than hold-to-talk
(e.g. Superwhisper's "Toggle Recording"). Turn it on from the menu bar; it is off by
default and replaces the gestures above while on.

- **Tap** — sends one short press of the trigger key. Tap to start, tap to stop.
- **Hold** — ignored, so the ring's own Hold & Talk gesture still goes only to the phone.

Taps are detected from the advertised collection count rather than the RECORDING flag:
a tap adds exactly one collection, a hold adds two or more. This also works while the
ring is connected to the phone app, where RECORDING adverts are often never seen. A hold
shorter than about a second adds only one collection and is treated as a tap.

## Build & run

```sh
./run.sh
```

Or grab a built `Index01Detector.app` and just open it. First launch: approve the
Bluetooth prompt, grant Accessibility (System Settings → Privacy & Security), relaunch.

Menu bar: pick a trigger key (fn/F13–F15 or record your own to match your Wispr Flow
hotkey), toggle Start at Login, and see permission status. "How to Use…" has the full guide.

## Notes

- Detection is BLE-based: ~½–1 s latency, occasionally more at long range. In
  Tap-to-Toggle mode a tap is only acted on once the ring advertises again after the
  press, which can take a few seconds while it syncs with the phone.
- The double-click needs a small beat between clicks — that's when the ring broadcasts
  its release.
- "Release Trigger Key" in the menu is the escape hatch if the key ever sticks.
