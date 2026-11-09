# FujiKit

Swift package and CLI for talking to a Fujifilm GFX100RF: PTP over USB through
ImageCaptureCore, and Fuji's own protocol over Wi-Fi.

## Layout

| File | Holds |
|---|---|
| `FujiWirelessMac/TetherView` | The tether session: connecting, the pump thread, settings, shooting |
| `FujiWirelessMac/TetherScreens`, `TetherSetupCard`, `TetherCommands` | The window and menus |
| `FujiWirelessMac/TetherHotspot` | The Mac's own access point: CoreWLAN host AP mode, a root helper for the gateway address and the system `bootpd` |
| `FujiXSDK`, `CFujiXSDK` | The FUJIFILM SDK bridge. Its variadic calls must go through C on Apple arm64 |
| `FujiWirelessMac/TetherTools` | `TetherLink`, keys and the focus wheel, crops, sequence and preset panels, reading image files |
| `FujiPTP` | Value labels, DHCP lease reading, saved shot names, ratings, the sequence planner and runner, presets |
| `fuji-cli` | `xsdk-probe`, the SDK from a terminal |

## Two apps, one binary

`build-app.sh` makes `FujiWireless.app` and the red `FujiUSB.app`. The bundle's `FujiLink` key (or `FUJI_LINK=usb`) picks the link. The USB app never touches the Mac's network, so it is safe to launch from a session running over Wi-Fi; `FujiWireless` is not, because starting it cuts Wi-Fi.

## Things that cost time to find

| Item | Value |
|---|---|
| Camera SoftAP | `192.168.0.1`, ports 55740 command, 55741 event, 55742 liveview — not the ISO 15740 |
| Wireless tethering | Different shape entirely: the computer listens on TCP `51560` and broadcasts to the subnet on UDP `51562`; the camera then connects in |
| libfuji's broadcast address | Hardcoded to `192.168.1.255`, which reaches nothing on another subnet. Derived from the interface here |
| Subnet collision | The camera's network is `192.168.0.x`, and so is a typical house LAN. With both up the routing table sends the camera's address to the router. `IP_BOUND_IF` pins the socket instead — pulling the ethernet cable also works |
| Transaction id | Fuji wants the first one (OpenSession) numbered 1, not 0 |
| Mac access point | Internet Sharing is no route here: `com.apple.InternetSharing` is gone and its daemon no longer reads `com.apple.nat.plist`. `CWInterface startHostAPModeWithSSID:...` starts one, and it runs on `ap1`, not `en0`, which goes inactive: gateway, DHCP and captures all belong on `ap1`. Channel 36 works. The SDK only uses interfaces named `en*` (`getNicInfo`) and binds TCP 51560 to that address, so en0 gets `192.168.78.1/32` and the app sends the 51562 broadcast on ap1 and relays 51560. |
| SDK discovery handshake | Read from `checkReceiveStr` and accepted by the SDK from a fake camera: lines `NOTIFY * HTTP/1.1`, `DSC: <ip>`, `CAMERANAME: <name>`, any line, `MX: 5`, `SERVICE: PCSS/1.0`, otherwise 403. The address comes from `DSC`, not the peer, and the SDK then connects to it on 15740 with no local bind Its security argument is undocumented: 3 and 4 are refused, 2 is open. A camera does associate with it |
| SDK model table | `XSDK.DAT` must be in the main bundle's `Contents/Resources`. Without it OpenEx silently falls back to FF0000, 51 calls, and most settings answer `API_NOTFOUND` (0x1013). GFX100RF is FF0021. The camera advertises 286 properties in wireless tether mode |
| SDK over USB | `FTLPTP.dylib` goes through ImageCaptureCore, so the device list fills on the main run loop: a blocked main thread detects nothing, the first Detect only starts it. The camera wants USB TETHER SHOOTING AUTO |
| SDK over USB, tested on the GFX100RF | Calls belong on a background thread with the main run loop free. Blocking main, even in a quit handler, turns every call into `COMMUNICATION` 0x2001. Liveview 30 fps, 198 MB RAF in 0.6 s, preview 1.6 MB. Prove changes with `fuji-cli xsdk-probe --usb --script file` or `FUJI_TETHER_DRIVE=file` on `FujiUSB` |
| Exposure mode against writes | Shutter in A or P and aperture in S or P answer `COMBINATION` 0x2003. Each mode keeps its own shutter and aperture |
| Focus position | Camera reports 545 to 1343 with over-travel 60, yet the lens runs 485 to 1452 and clamps by itself. Do not clamp on this side |
| Lock buttons | With LOCK BUTTON on Switch, AE-L stays on after release; a second press clears it. AF-L clears on release |
| Side effects | Turning subject detection on turns face detection and eye AF off, and they stay off when it goes back |
| Liveview rate | Every SDK call shares one lock and each is a USB round trip. Frames: read on the pump thread, decoded (and peaking or zebra worked in, one shared CIContext) on `fuji.tether.decode`, shown by setting a `CALayer`'s contents, so no SwiftUI rebuild per frame. Polling follows `FujiPollSchedule` and waits for the gap after a frame before each call. The 2026-11-09 rework of this path has not been measured on a camera yet |
| Call cost over USB | With liveview on: value reads 6 to 10 ms, focus mode 44, focus position 24, capShutter 42, capAperture 130. Liveview tops out at 29 fps whatever its size or quality |
| Aspect ratio | Taken from the body's dial while in camera priority; PC priority freezes whatever was there and the dial stops counting (dial on 5:4, liveview 65:24 until priority went to 1 and back; connecting the app takes the dial as it stands). Liveview, the JPEG or HEIF and RAF tag 0x115 all follow it. With RAW alone everything stays 4:3 and image size reads a meaningless fixed L 4:3; with a JPEG or HEIF it opens to every size and ratio. Delivered format can still differ from the image format value, which read JPEG over a HEIC |
| `FORCEMODE_BUSY` 0x1016 | OpenEx answered this for a moment while the dial was being changed, then cleared by itself. `open` tries `SetForceMode`, which has never run: the case passed before it could be exercised |
| Star focus | `FujiStarFocus` measures half-flux diameter in the middle quarter of liveview (what the loupe shows) and fits the lowest point of a focus sweep. Astro mode keeps the result as the star focus position. Not yet run against a sky or a camera |
| Movie mode | `XSDK_GetMode` 0x100 and up. The SDK says most still calls are refused there, so the app reads `XSDKControl.movieAll`: XSDK_*Movie* exposure calls plus `FujiMovieTable`, generated by `Tools/gen_movie_table.py` from `GFX100RF_MOV.h`, `XAPIOpt_MOV.H` and the manual's value lists. REC is ReleaseEx 0x40000 / 0x4. None of it has met a camera in movie mode yet |
| Made on the Mac | `FujiMake`: timelapse movies (AVAssetWriter), focus stacks (per-pixel Laplacian, no alignment), exposure fusion (Mertens weights, smoothed). `FujiRecipe` reads and writes recipes in the usual "Setting: value" form. Client view, phone remote (HTTP on 8765, random key in the path), barcode naming (Vision), waveform. Card playback APIs are -1 on the GFX100RF: no card browsing |
| AF frame grid | `CapFocusArea` 0x2235: h -6 to 6, v -4 to 4 at 4:3, narrower under a crop. Pitch is 812 of the sensor's 11648 by 8736 pixels, measured from FocusPixel, v positive upwards. `FujiAFGrid` |
| `0xD043` | INT16 while every other property in the flash block is UINT16. This is why sign has to be a table and cannot be a rule |

## What libgphoto2 confirms (2.5.34, `camlibs/ptp2`)

Checked against the tarball on 2026-09-15. libptp2 has no Fuji code at all;
everything below is libgphoto2. It has 208 Fuji property codes and all 208
are already named here, so it adds no new codes and no sign corrections.

| Item | libgphoto2 | Here |
|---|---|---|
| Wi-Fi init packet | 82 bytes fixed, magic `0x8f53e4f2` at 8, GUID at 12, UCS-2 host name at 28. X-T4 drops the socket on any other length | Same, `FujiXAppSession` |
| Wi-Fi session start | `DF01 = 5`, read `DF24` and write the same value back, `InitiateOpenCapture(0,0)`, then connect 55741 and 55742 | XApp path uses `DF01 = 22`; the legacy fallback is this sequence |
| Event / JPEG pipes | 4-byte length only, no type field. JPEG frames carry 14 bytes of header before `FF D8` | Same |
| Still capture | `D207 = 2`, `D208 = 0x0200` + `0x100E`, poll `D209` until ≠ 1 (2 ok, 3 no focus), `D208 = 0x0304` + `0x100E`, drain `D212` | Values in `FujiPropertyValues.captureAction`. On the GFX100RF over wireless these writes are ACKed but inert; BLE fires the shutter |
| `D212` event list | `u16 count`, then `(u16 code, u32 value)` × count | Same parser, `FujiPTPCapture` |
| `0x902B` | `u32 count`, then `(u32 size + DPD)` × count | Same parser, `FujiPropertyValues` |
| USB liveview | After `InitiateOpenCapture`, fixed handle `0x80000001` via GetObjectInfo / GetObject / DeleteObject per frame. Wi-Fi uses the JPEG pipe. `0x9022` is defined but unused there | `0x9022` is the capture-preview path here |
| `0x500D` values | Full accepted list, BULB to 1/32000, in `fuji_new_shutterspeed[]` | `FujiPropertyValues.exposureTimeTable` |
| `D218` aperture | Third-stop index: f/1.8 = 10, f/2 = 12, f/5.6 = 30, f/36 = 62 | Not used; `0x5007` hundredths is the live path |
| Partial reads | Fuji refuses GetPartialObject (gphoto issue 653) | Gallery uses GetThumb only |
| Model table | Ends at X-E5 `0x0313`; no GFX100RF | — |

Name disagreements on shared codes are cosmetic except D028, D02A, D02B,
D229, D22A, where libgphoto2's own comments carry a question mark. The SDK
names used here stand.

Reference for the protocol itself: <https://github.com/Junsudo/fuji-ptp-notes>
