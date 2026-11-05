# FujiKit / FujiWireless

Wireless tethered shooting for a Fujifilm GFX100RF on a Mac, with no cable and
no router.

**FujiWireless.app** raises its own Wi-Fi access point, shows the network name
and password to enter on the camera, then drives the camera through the
FUJIFILM Camera Control SDK: liveview, shutter, autofocus, exposure and picture
settings, and pictures saved to the Mac.

The Wi-Fi radio serves the camera while the access point is up, so the Mac has
no internet over Wi-Fi until the app quits or the hotspot is turned off.

## Build

```bash
./build-app.sh --install
```

Builds `dist/FujiWireless.app`, copies it to `~/Applications` and opens it. The
first start asks for an administrator password once, to install the helper that
gives the access point its address.

## Layout

| Path | What |
|---|---|
| `Sources/FujiWirelessMac/` | the SwiftUI app: tether session, screens, hotspot, menus |
| `Sources/FujiXSDK/`, `Sources/CFujiXSDK/` | bridge to the FUJIFILM SDK; variadic SDK calls go through C |
| `Vendor/FujiXSDK/` | the SDK runtime and headers |
| `Sources/FujiPTP/` | USB PTP, property tables, value labels, DHCP, saved shot names |
| `Sources/FujiUSBRaw/` | raw USB PTP via libusb |
| `Sources/FujiKit/` | Bluetooth client, used by the CLI |
| `Sources/fuji-cli/` | the CLI (`usb-*`, `xsdk-probe`, Bluetooth commands) |
| `Sources/fuji-unit-test/` | offline unit tests |
| `App/`, `build-app.sh` | bundle definition, icon and build |
| `NOTES-oss-harvest.md` | protocol facts mined from open source projects |
| `CLAUDE.md` | working notes on the things that cost time to find |

## Check the look without a camera

```bash
FUJI_TETHER_RENDER=/tmp/tether FUJI_TETHER_RENDER_PHOTO=photo.jpg .build/release/FujiWirelessMac
```

Draws every state of the window to a PNG. Adding `FUJI_TETHER_CHROME=/tmp/tether/window.png`
opens the real window for a moment and clicks its top bar.

## Tests

```bash
./run-tests.sh
```

## Protocol reference

<https://github.com/Junsudo/fuji-ptp-notes>
