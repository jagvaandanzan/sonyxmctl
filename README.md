# sonyxmctl / XMControl

> **Beta.** Tested on the **WH-1000XM6** with **macOS 26 (Tahoe)**. Other XM5/XM6-era models and macOS 13–15 should work but haven't been tested yet. If you try one, please [open an issue](https://github.com/jagvaandanzan/sonyxmctl/issues) and say what worked and what didn't. Include your model, macOS version and `~/.sonyxmctl.log`.

Switch your Sony headphones' listening mode (Noise Cancelling / Ambient Sound / Off) — and toggle Cinema (spatial upmix) — from the macOS command line, or a global keyboard shortcut. No official Sony app exists for the Mac; this fills that gap for the everyday actions.

```
sonyxmctl cycle AA:BB:CC:DD:EE:FF     # toggle nc <-> ambient
sonyxmctl nc AA:BB:CC:DD:EE:FF        # noise cancelling
sonyxmctl ambient AA:BB:CC:DD:EE:FF   # ambient sound
sonyxmctl off AA:BB:CC:DD:EE:FF
sonyxmctl cinema AA:BB:CC:DD:EE:FF    # toggle Cinema (spatial upmix) on/off
sonyxmctl list                        # find your headphones' MAC address
sonyxmctl stop                        # stop the background daemon, release the headphones
sonyxmctl status                      # battery, mode, EQ... (key=value lines)
sonyxmctl set ambient 12              # ambient level 1-20 (also: voice 0|1, cinema 0|1,
sonyxmctl set eq 49                   #   eq PRESET_ID, eqbands 0,1,2,..., clearbass N)
```

Or use the menu bar app, **XMControl**, for the same things with recordable global shortcuts and an equalizer window (see below).

The first press starts a small background daemon that stays connected to the headphones, so every press after it is **near-instant** (~0.5 s instead of ~4–5 s).

Tested with the **WH-1000XM6** on macOS 26 (Tahoe). Any device supported by [SonyHeadphonesClient](https://github.com/mos9527/SonyHeadphonesClient)'s v2 protocol (XM5/XM6-era) should work — this tool is a thin CLI on top of that project's `libmdr` protocol library.

## Install

```sh
curl -fsSL https://raw.githubusercontent.com/jagvaandanzan/sonyxmctl/main/install.sh | sh
```

That's it: it puts **XMControl.app** in /Applications and opens it. Click the headphones icon in the menu bar → **Settings…** → pick your headphones and record your shortcuts. Allow Bluetooth when macOS asks. Run the same command again to update.

<details>
<summary>Manual download, or build from source</summary>

**Manual:** download `XMControl.zip` from [Releases](https://github.com/jagvaandanzan/sonyxmctl/releases/latest), unzip it and drag **XMControl** to Applications. The app isn't notarized, so macOS blocks the first open of a browser download. Go to *System Settings → Privacy & Security* and click **Open Anyway** (or run `xattr -dr com.apple.quarantine /Applications/XMControl.app`). The install script avoids this.

**From source:** you need the Xcode Command Line Tools and CMake ≥ 3.31 (`brew install cmake`).

```sh
git clone https://github.com/jagvaandanzan/sonyxmctl.git
cd sonyxmctl
cmake -B build
cmake --build build
```

This fetches `SonyHeadphonesClient` at a pinned commit, applies a small [macOS 26 patch](patches/macos26-rfcomm.patch), and produces `build/XMControl.app` (the menu bar app) and `build/sonyxmctl.app` (the CLI's helper).
</details>

### Command line

`bin/sonyxmctl` uses the repo's build, or else the helper inside an installed XMControl.app:

```sh
./bin/sonyxmctl list                          # find your MAC address
./bin/sonyxmctl cycle 80:99:E7:FF:37:58       # try it (use YOUR MAC)
```

First run: macOS will ask to let the app (or your terminal) use **Bluetooth**. Allow it. If a run dies instantly with no output, grant your terminal Bluetooth access in *System Settings → Privacy & Security → Bluetooth*.

## Menu bar app (XMControl)

Installed by the script above (or built at `build/XMControl.app`):

- **Settings…** → pick your headphones, then click a shortcut button and press keys to record it. Actions: switch NC ↔ Ambient, Noise Cancelling, Ambient, Off, Focus on Voice, Cinema, next EQ preset. Shortcuts work from any app, with no Accessibility permission. Press ⌫ while recording to remove one.
- The menu shows the model, battery and current mode, and has the ambient level slider, Focus on Voice, Cinema and EQ presets. **Equalizer → Customize…** opens the band sliders. On the XM6, moving a slider switches the headphones to the *Manual* preset.
- **Disconnect** releases the headphones for the phone app. The next shortcut reconnects. **Quit** releases them too.
- *Open at login* is in Settings.

The app uses the same background daemon as the CLI (it carries its own copy of `sonyxmctl.app`), so the two work together. If you use the app, you can delete the Shortcuts-app hotkeys below.

## Bind it to a keyboard shortcut (without the app)

1. Open the **Shortcuts** app → new shortcut → add a **Run Shell Script** action:
   ```sh
   /path/to/sonyxmctl/bin/sonyxmctl cycle AA:BB:CC:DD:EE:FF
   ```
   Use the `bin/sonyxmctl` wrapper (not a raw `open -W … --args …` command): it starts the background daemon on first use and forwards every press to it, so presses are near-instant. It also retries the connection automatically — the first RFCOMM open often times out when the headphones have been idle.

   Shortcuts needs the **absolute** path to the wrapper. To find it, run this in the repo folder and paste the result:
   ```sh
   echo "$(pwd)/bin/sonyxmctl"
   ```
2. Click the ⓘ info panel → **Add Keyboard Shortcut** → press your combo (e.g. ⌃⌥⌘N).
3. Press it from anywhere. First press: allow the Bluetooth permission prompt.

One `cycle` hotkey toggles between `nc` and `ambient` (it never turns the feature off). For dedicated keys, make separate shortcuts with `nc` / `ambient` / `off` / `cinema`. `cinema` toggles Cinema (spatial upmix), which is independent of the listening mode — you can have it on with NC or Ambient.

## Things to know

- **First press ~5 s, then ~0.5 s per press.** The first press starts a daemon that connects once and stays connected (a periodic keepalive stops the headphones from dropping the idle channel); later presses just talk to it over a Unix socket. The headphones announce each change.
- **One controller at a time.** Sony firmware accepts a single control connection — and the daemon *holds* it while running. If the [web client](https://mos9527.com/SonyHeadphonesClient/) or the Sound Connect phone app needs to connect, run `sonyxmctl stop` first (and vice versa: if another controller is connected, sonyxmctl times out). It fails harmlessly after ~15 s if the headphones are off.
- The `.app` + `open` dance is **required**, not cosmetic — see below.
- The daemon logs to `~/.sonyxmctl.log`. Check it first when something misbehaves. It stays small: past 1 MB it rotates to `~/.sonyxmctl.log.old`, and repeated messages are written once with a count.
- While the headphones are off or out of range, the daemon retries less and less often, down to once a minute. A shortcut press still connects right away.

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
| `Failed to open RFCOMM channel: 0xe00002bc` | Transient: the first channel-open after the headphones sit idle times out; an immediate retry succeeds. `bin/sonyxmctl` retries automatically — if you call `open -W … --args …` directly (e.g. in a Shortcuts action), switch to the wrapper. |
| `init failed`, or presses stop working after a rebuild | Stale daemon (e.g. still running an old binary). Run `sonyxmctl stop` and press again — the next press starts a fresh one. |
| Phone / web client can't connect | The daemon is holding the control connection. Run `sonyxmctl stop` to release it. |
| `Service not found on device` | Device not paired, or an unsupported (v1-protocol) model like the XM3/XM4. |

## Credits

- [mos9527/SonyHeadphonesClient](https://github.com/mos9527/SonyHeadphonesClient) — the protocol implementation (`libmdr`) this tool is built on.
- [Plutoberth/SonyHeadphonesClient](https://github.com/Plutoberth/SonyHeadphonesClient) — the original reverse-engineering effort.

## Disclaimer

XMControl and sonyxmctl are an independent open-source project. They are not affiliated with, endorsed by or supported by Sony. Sony, WH-1000XM5 and WH-1000XM6 are trademarks of Sony Group Corporation, used here only to say which headphones this works with. The project uses a reverse-engineered protocol, so use it at your own risk.

## License

MIT. The fetched SonyHeadphonesClient sources retain their own [MIT license](https://github.com/mos9527/SonyHeadphonesClient/blob/rewrite/LICENSE).

## Releasing

Push a tag (`git tag v1.0.0 && git push origin v1.0.0`). The `release` workflow builds a universal (Apple Silicon + Intel, macOS 13+) `XMControl.app` and attaches `XMControl.zip` to a GitHub Release, which is what `install.sh` downloads.
