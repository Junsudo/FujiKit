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
| `FujiPTP` | Value labels, DHCP lease reading, saved shot names, small helpers |
| `fuji-cli` | `xsdk-probe`, the SDK from a terminal |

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
