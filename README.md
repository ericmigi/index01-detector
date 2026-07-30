# index01-detector

Throwaway Mac CLI that scans for Index 01 (ring) BLE advertising packets and prints each one.
Only sees rings that are advertising, i.e. awake and **not connected** to a phone.

```sh
./run.sh
```

Prints one line per advertisement: firmware image (primary/failsafe/prodtest), state
fingerprint, collection count, and flags (`RECORDING` = button held / in collection state).
Button press is detectable as the `RECORDING` flag plus a collection-count increment.

Payload format from `pebble_ai_firmware_context.md` §9 (source of truth:
`HaversineAdvertisement.c` in HaversineSatelliteLibrary). Service UUID from CoreApp's
`libindex` `RealScanning.kt`.

First run triggers a macOS Bluetooth permission prompt for "index01-detector" — approve it.
