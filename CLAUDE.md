# FujiKit

Swift package and CLI for talking to a Fujifilm GFX100RF: PTP over USB through
ImageCaptureCore, and Fuji's own protocol over Wi-Fi.

## Layout

| File | Holds |
|---|---|
| `FujiWirelessMac/TetherView` | The tether session's stored state; its methods are extensions by section in `TetherConnect`, `TetherPump`, `TetherFocus`, `TetherShooting`, `TetherLibrary` |
| `FujiWirelessMac/TetherScreens`, `TetherShootingScreen`, `TetherPreviewScreen`, `TetherReviewScreen`, `TetherInspectorScreen`, `TetherSetupCard`, `TetherCommands` | The window and menus; `TetherRender` draws them to PNGs without a camera |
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
| Liveview rate | Every SDK call shares one lock and each is a USB round trip. Frames: read on the pump thread, decoded (and peaking or zebra worked in, one shared CIContext) on `fuji.tether.decode`, shown by setting a `CALayer`'s contents, so no SwiftUI rebuild per frame. Polling follows `FujiPollSchedule` and waits for the gap after a frame before each call. Measured 2026-11-09 over USB: median 22 fps, 27 to 32 in quiet stretches, frame to screen 5 to 14 ms (app side only; shutter to screen not measured) |
| Call cost over USB | With liveview on: value reads 6 to 10 ms, focus mode 44, focus position 24, capShutter 42, capAperture 130. Liveview tops out at 29 fps whatever its size or quality |
| Aspect ratio | Taken from the body's dial while in camera priority; PC priority freezes whatever was there and the dial stops counting (dial on 5:4, liveview 65:24 until priority went to 1 and back; connecting the app takes the dial as it stands). Liveview, the JPEG or HEIF and RAF tag 0x115 all follow it. With RAW alone everything stays 4:3 and image size reads a meaningless fixed L 4:3; with a JPEG or HEIF it opens to every size and ratio. Delivered format can still differ from the image format value, which read JPEG over a HEIC |
| `FORCEMODE_BUSY` 0x1016 | OpenEx answered this for a moment while the dial was being changed, then cleared by itself. `open` tries `SetForceMode`. After a test run the body refused every write with it until `SetForceMode` (fuji-cli `forceshoot`), which cleared it at once |
| Star focus | `FujiStarFocus` measures half-flux diameter in the middle quarter of liveview (what the loupe shows) and fits the lowest point of a focus sweep. Astro mode keeps the result as the star focus position. On the camera the measure ran in the loupe (indoors, 5 "stars" found on cloth); never against a sky. Saving reads the lens position in MF for a moment, since AF reads it as 0 |
| Movie mode | On this body the DRIVE MODE (8), see below; `XSDK_GetMode` where a body has it. The SDK says most still calls are refused there, so the app reads `XSDKControl.movieAll`: XSDK_*Movie* exposure calls plus `FujiMovieTable`, generated by `Tools/gen_movie_table.py` from `GFX100RF_MOV.h`, `XAPIOpt_MOV.H` and the manual's value lists. Switching in and out, REC by full press, mic, timecode and heat work on the camera. The movie exposure and table controls have not been read or written in movie mode yet; GetMovieShutterSpeed in camera priority read 429496732000 |
| Made on the Mac | `FujiMake`: timelapse movies (AVAssetWriter), focus stacks (per-pixel Laplacian, no alignment), exposure fusion (Mertens weights, smoothed). `FujiRecipe` reads and writes recipes in the usual "Setting: value" form. Client view, barcode naming (Vision), waveform. Card playback APIs are -1 on the GFX100RF: no card browsing |
| AF frame grid | `CapFocusArea` 0x2235: h -6 to 6, v -4 to 4 at 4:3, narrower under a crop (the SDK manual's tables, pp. 238-245, give every ratio; 65:24 is v -2 to 2). Size by AF mode: single 1 to 6, zone 17 to 20 (3x3, 5x3, 5x5, 7x7), wide 0, tracking 3; a click keeps the size the camera has. Pitch is 812 of the sensor's 11648 by 8736 pixels, measured from FocusPixel, v positive upwards. `FujiAFGrid` |
| fuji-cli and `XSDK.DAT` | The CLI needs the model table beside its binary (`.build/debug/XSDK.DAT`); without it clock, zone, limiter and focus calls answer API_NOTFOUND. `run-all.sh` copies it |
| Not on this body over USB | `GetMode`/`SetMode`/`CapMode` UNSUPPORTED (0x1005). Movie is DRIVE MODE 8, offered only in camera priority (PC priority lists Single alone and refuses 8 with COMBINATION; with 8 set, PC priority is refused too). The app reads movie from the drive and switches through it. There REC 0x40000 is not in CapReleaseEx and answers COMBINATION; a full press (ReleaseEx 0x30000 then 0x3) starts recording and the next one stops it, which `startRecording` falls back to. 0x20000000/0x2000 appear only in movie and answer 0x1008. Mic levels, timecode and heat read fine. `SetFocusOperation` UNSUPPORTED: held arrows repeat single steps. `GetChangedProperty` never returns. Custom AUTO POWER OFF reads 0 with no range |
| Busy detail bits | XAPI.H 0x1 S1 to 0x200. The GFX100RF answers 0x80 (RECORDING in the header) for stills liveview, never 0x100; 0x82 with AE-L on |
| Bulb with AF | AF-S with focus priority: a failed AF leaves the shutter shut and ReleaseEx returns AF status 0. `beginBulb` throws on it; bulb frames want MF |
| Camera clock | GetDateTime reads seconds as 0. HOME, +9:00, YY.MM.DD here. Drift is judged in whole minutes |
| ZONE CUSTOM | Three slots, h 1 to 13 and v 1 to 9 (the AF grid); read 5x3, 7x3, 7x1 |
| Priority and FORCEMODE_BUSY | After a run the body answered every write, priority included, with FORCEMODE_BUSY; `SetForceMode` (fuji-cli `forceshoot`) cleared it at once. Camera and PC priority each keep their own value of some settings: DRIVE MODE set to CH in 1 still reads Single in 2 and comes back as CH in 1; focus mode read MF in 1 and AF-S in 2. PC priority offers DRIVE Single only, so continuous and bracketing from the app are not reachable this way. Snapshots are taken in 2 |
| Sleep over USB | With AUTO POWER OFF on, the body leaves the USB bus entirely when it sleeps (15 s setting: gone within 20 s, not back until a button press). Asleep it shows no USB device at all, not even by vendor id, and pulling and replugging the cable does not wake it either, so a hub with per-port power would not help. Nothing over USB wakes it; the app only keeps it awake (AUTO POWER OFF to Off while connected, put back on quit) |
| SDK code table | The model module answers `XSDK_APICode2APIInfo(code, name, count, shape)` without a camera; `Tools/sdk/api_table.c` dumps it. GFX100RF: 681 codes, 110 of them in no header (shutter type, CH/CL fps, program shift, ISO auto, custom slot names and writes, flash, camera status and rotation, a second DRIVE MODE at 0x4051), 64 refused. 182 more module functions have no code: 39 are the bodies of exported XSDK_ functions, 143 have no route at all (photometry level, liveview exposure, BKT, flash modes, MB-D200 and non-CPU lens names that read like a shared code base). All of it in `Tools/sdk/*.tsv`, with parameter names from the SDK's own trace strings. `XSDK_GetPropertyValue`/`GetPropertyCaps` reach raw PTP properties by number; none of this has met a camera yet |
| Firmware setting names | fujimod's `catalog/firmware/gfx100rf/1.13/ui-setting-names` lists the body's 3866 internal settings by name and number, with no SDK codes. Matched by name in `Tools/sdk/gfx100rf_firmware_names.tsv` (guesses, not tested). Numbers 2905 to 2933 are a PC block (priority, liveview exposure and WB, card writing, standby, function lock password, backup, sensitivity gain low and high), which the undocumented and unrouted SDK calls line up with. CAMERA_OPE_LOCK 3074 and C2PA exist in 1.13. fujimod's ff80 service protocol has no GFX100RF body definition |
| DEPTH-OF-FIELD SCALE | SDK 0x2276 to 0x2278, in no header. `SDK_SetDOFScale` writes PTP `0xD028` (UINT16) with the value unchanged; that is the code libgphoto2 calls CommandDialMode with a question mark. 1 pixel basis, 2 film format basis by the order of the camera manual. The near and far marks of GetFocusLimiterIndicator, drawn on the focus control, are the camera's own |
| SDK manual tables as pictures | Pages 231-245 (focus area by ratio), 275 (focus position over-travel), 432 (frame guide directions) and the movie menu pages hold their content as images: `pdftotext` returns only the headings. `pdfimages -list` finds them; read the page itself |
| SDK on iOS | No iOS SDK is published, but the macOS binaries link nothing macOS-only. `Tools/sdk/ios_retag.sh` thins them to arm64, retags the platform with `vtool` and fixes the framework paths; `Tools/ios-probe` embeds them. On an iPhone (iOS 27) all four load and `XSDK_Init` and `Detect` return 0. Each binary must be signed as a plain Mach-O: signed inside its macOS bundle the signature binds Info.plist and iOS answers code signature invalid. XAPI finds model modules at `../../../FFxxxxAPI.bundle`, so the bundle folders stay. Not yet tried with a camera on the phone |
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
