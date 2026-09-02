# FujiKit / FujiWireless

Control a Fujifilm **GFX100RF** from a Mac — over the camera's own Wi-Fi (no
router, no cables) and over USB. A Swift package, a command-line tool, and a
SwiftUI macOS app, all built on a hand-written implementation of Fuji's
undocumented "XApp" PTP/IP protocol.

## The product

**FujiWireless.app** — a macOS app that pairs with the camera over Bluetooth,
brings up its SoftAP Wi-Fi, and gives you:

- **Live view** — the camera's 30 fps stream, with focus-peaking, zebra,
  histogram/waveform/vectorscope, a 2.5× punch-in, and A/B compare overlays.
- **Shooting** — shutter (BLE + the proven Wi-Fi PTP recipe), movie record,
  bulb, self-timer, interval, HDR bracketing, with a per-shot verdict that
  confirms a file actually landed on the card.
- **Camera settings** — every property the camera advertises right now, read
  live and written with the camera's own legal-value list (ISO, WB, film
  simulation, aperture/EV where the exposure program allows, shutter and EV
  via the relative step opcodes).
- **Focus** — tap-to-focus, manual-focus by absolute pulse position, and
  continuous focus drive.
- **Gallery** — browse the card, pull thumbnails and full-resolution files.
- **Diagnostics** — a full wire-level session log, an auto-tester that probes
  which properties the body actually accepts, and a set of labelled protocol
  experiments.

### Build it

```bash
./build-app.sh              # → dist/FujiWireless.app
./build-app.sh --install    # also copy to ~/Applications and launch
```

The app needs Bluetooth, Local Network and Location permission (Location is
what lets macOS name the Wi-Fi network it joins). It is ad-hoc signed by the
build script; Gatekeeper will ask you to approve it the first time.

## Layout

| Path | What |
|---|---|
| `Sources/FujiWirelessMac/` | the SwiftUI app |
| `Sources/FujiPTP/FujiXAppSession.swift` | the Wi-Fi XApp PTP/IP session — the core |
| `Sources/FujiPTP/` | property tables, value decoding, capability model |
| `Sources/FujiUSBRaw/` | raw USB PTP via libusb (works in any connection mode) |
| `Sources/FujiKit/` | the BLE handoff (wake, pair, SoftAP request) |
| `Sources/fuji-cli/` | the CLI (`usb-*`, `wifi-*`, `usb-bench`, …) |
| `Sources/fuji-unit-test/`, `fuji-mock-test/`, `Tools/fuji_mock.py` | offline regression: wire-encoding unit tests + a PTP/IP mock server |
| `App/Info.plist`, `build-app.sh` | the app bundle definition + reproducible build |
| `capture-xapp.sh` | capture the official XApp's own traffic (rvictl + tcpdump) |
| `NOTES-oss-harvest.md` | catalogue of protocol facts/quirks mined from the OSS ecosystem |
| `CLAUDE.md` | working notes on the things that cost time to find |

### CLI

```bash
swift build -c release
.build/release/fuji-cli usb-bench --all     # run the app's probe suite over USB
.build/release/fuji-cli wifi-connect        # BLE → SoftAP → PTP, with a transfer proof
```

### Tests

```bash
./run-tests.sh    # unit suite + mock-server round-trip, offline
```

## Protocol reference

<https://github.com/Junsudo/fuji-ptp-notes>

Much of what is known here was reverse-engineered against the real camera and
cross-checked with petabyt/libfuji, malc0mn/ptp-ip, hkr/fuji-cam-wifi-tool,
gkoh/furble and the official Fuji SDK. See `NOTES-oss-harvest.md` and
`CLAUDE.md` for the hard-won details.
