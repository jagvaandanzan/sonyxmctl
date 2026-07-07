# sonyxmctl

Switch your Sony headphones' listening mode (Noise Cancelling / Ambient Sound / Off) from the macOS command line — or a global keyboard shortcut. No official Sony app exists for the Mac; this fills that gap for one specific, everyday action.

```
sonyxmctl cycle AA:BB:CC:DD:EE:FF     # nc -> ambient -> off -> nc, like the NC/AMB button
sonyxmctl nc AA:BB:CC:DD:EE:FF        # noise cancelling
sonyxmctl ambient AA:BB:CC:DD:EE:FF   # ambient sound
sonyxmctl off AA:BB:CC:DD:EE:FF
sonyxmctl list                        # find your headphones' MAC address
```

Tested with the **WH-1000XM6** on macOS 26 (Tahoe). Any device supported by [SonyHeadphonesClient](https://github.com/mos9527/SonyHeadphonesClient)'s v2 protocol (XM5/XM6-era) should work — this tool is a thin CLI on top of that project's `libmdr` protocol library.

## Install

Requirements: Xcode Command Line Tools, CMake ≥ 3.31 (`brew install cmake`).

```sh
git clone https://github.com/jagvaandanzan/sonyxmctl.git
cd sonyxmctl
cmake -B build
cmake --build build
```

This fetches `SonyHeadphonesClient` at a pinned commit, applies a small [macOS 26 patch](patches/macos26-rfcomm.patch), and produces `build/sonyxmctl.app` plus nothing else. Use the `bin/sonyxmctl` wrapper to run it:

```sh
./bin/sonyxmctl list                          # find your MAC address
./bin/sonyxmctl cycle 80:99:E7:FF:37:58       # try it (use YOUR MAC)
```

First run: macOS will ask to let the app (or your terminal) use **Bluetooth** — allow it. If a run dies instantly with no output, grant your terminal Bluetooth access in *System Settings → Privacy & Security → Bluetooth*.

## Bind it to a keyboard shortcut

1. Open the **Shortcuts** app → new shortcut → add a **Run Shell Script** action:
   ```sh
   open -W /path/to/sonyxmctl/build/sonyxmctl.app --args cycle AA:BB:CC:DD:EE:FF
   ```
2. Click the ⓘ info panel → **Add Keyboard Shortcut** → press your combo (e.g. ⌃⌥⌘N).
3. Press it from anywhere. First press: allow the Bluetooth permission prompt.

One `cycle` hotkey mirrors the headphones' own NC/AMB button. For dedicated keys, make three shortcuts with `nc` / `ambient` / `off`.

## Things to know

- **~3–4 s latency per press** — each invocation opens a fresh Bluetooth connection, switches the mode, and exits. The headphones announce the change.
- **One controller at a time.** Sony firmware accepts a single control connection: if the [web client](https://mos9527.com/SonyHeadphonesClient/) or the Sound Connect phone app is connected, sonyxmctl times out (and vice versa). It fails harmlessly after ~15 s if the headphones are off.
- The `.app` + `open` dance is **required**, not cosmetic — see below.

## Why an .app bundle? (macOS 26 notes)

Two macOS 26 (Tahoe) behaviors this repo works around, discovered the hard way:

1. **bluetoothd only allows classic RFCOMM connections from LaunchServices-launched apps.** Terminal-spawned binaries are classified as `launchType: daemon` and their channel-open fails with a generic `kIOReturnError` (`handleSetPeerState, invalid peer` in the daemon log). Chrome can connect; your CLI can't. Hence: `.app` bundle, launched via `open`.
2. **`-[IOBluetoothDevice openRFCOMMChannelAsync:...]` is broken** — the completion callback never fires (the request never reaches bluetoothd). The synchronous variant works. The bundled patch switches `libmdr`'s macOS backend to `openRFCOMMChannelSync`.

Also included: an experimental **BLE (GATT) backend** (`src/BLEConnection.mm`, used when the target is a name instead of a MAC). Sony gates the Tandem control service (`5B833E20…`) behind LE Audio mode, so on most setups classic Bluetooth is the only transport that works. It's kept for LE Audio users and future archaeology (`SONYXMCTL_DEBUG=1`, `SONYXMCTL_SERVICE`, `SONYXMCTL_WRITE_CHAR`, `SONYXMCTL_NOTIFY_CHAR` env overrides).

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| Dies instantly, exit 134, no output | Bluetooth TCC: grant your terminal (and/or the app) Bluetooth in System Settings → Privacy & Security → Bluetooth. |
| `connect timed out` when run directly from a terminal | Expected on macOS 26 — classic Bluetooth requires the `open sonyxmctl.app --args …` launch path (use `bin/sonyxmctl`). |
| `connect timed out` via the app | Headphones off/out of range, or another controller (web client, Sound Connect on your phone) holds the connection. |
| `Service not found on device` | Device not paired, or an unsupported (v1-protocol) model like the XM3/XM4. |

## Credits

- [mos9527/SonyHeadphonesClient](https://github.com/mos9527/SonyHeadphonesClient) — the protocol implementation (`libmdr`) this tool is built on.
- [Plutoberth/SonyHeadphonesClient](https://github.com/Plutoberth/SonyHeadphonesClient) — the original reverse-engineering effort.

## License

MIT. The fetched SonyHeadphonesClient sources retain their own [MIT license](https://github.com/mos9527/SonyHeadphonesClient/blob/rewrite/LICENSE).
