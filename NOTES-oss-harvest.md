# OSS Harvest — every interesting feature / trick / quirk from the Fuji repos

Generated 2026-08-24 from an exhaustive read of petabyt/{libfuji,fudge,vcam,camlib},
hkr/fuji-cam-wifi-tool, malc0mn/ptp-ip, gkoh/furble, tiredboffin/fffw,
Junsudo/fuji-ptp-notes — 890 files listed, 382 read, 221 raw items, curated.

## Highest-value shortlist

### 1. gated 0x9050-56 prelude; wrong order = AccessDenied

XApp modern gallery-import prelude: a strict gated opcode sequence that returns AccessDenied (0x2013) if any step is out of order. Order: OpenSession -> SetProp ClientState(0xDF01)=20 -> GetProp DF28(RemotePhotoViewExVersion, reads 3) -> SetProp DF28=3 -> SetProp D226(CompressSmall)=0 -> SetProp D227(EnableCorrectFileSize)=0 -> GetProp D244(StorageID) -> 0x9054 GetExtensionObjectInfo(handle 0x10000001) -> 0x9055 GetExtensionThumb(0x10000001) -> 0x9050 GetImageImportFolders -> 0x9053 GetImageImportDates(0, 0x7530) -> GetProp D620(count) -> GetProp D621(handles, sorted newest-first, must equal D620). THEN per-file 0x1008/0x100A/0x101B. Handle 0x10000001 is a sentinel for 'newest object'; 0x9053 params must be exactly (0,0x7530).

**Why**: GFX100RF is a modern XApp body, so this is very likely the import path it wants. If FujiWirelessMac's gallery/import is flaky, wrong prelude ordering is the prime suspect. We model 0x902B + standard file ops but likely miss the whole 0x9050-0x9056 + D620/D621 prelude. vcam can be stood up as a local GFX100II fake to test it.
**Transport**: SoftAP  **Source**: petabyt/libfuji (fuji.c:292,661), petabyt/vcam (fuji/fuji.c:264-719, scripts/smoke-gfx100ii.py:292-326)

### 2. sizes are fake w/o D227; 0xffffffff >4GB

ObjectInfo.compressed_size is FAKE unless you toggle D227. With D227(EnableCorrectFileSize)=0 (default) the camera reports ~100KB (0x19000) for every file; set D227=1 immediately before GetObjectInfo/GetPartialObject to get the true size, then back to 0 (leaving it on slows GetThumb / gallery). Separately, for files >4GB compressed_size SATURATES to 0xffffffff regardless of D227 — you must ignore the declared size and drive GetPartialObject until a returned chunk is shorter than requested (short-read == EOF). D226(CompressSmall)=1 (XApp uses 2) is a distinct knob that makes the camera hand back a 400-800KB recompressed quick-preview instead of full-res.

**Why**: If our download loop trusts compressed_size we are silently truncating every file to ~100KB, or breaking on >4GB movies. Two real correctness bugs plus a free 'fast preview' download mode for gallery scrubbing.
**Transport**: USB+SoftAP  **Source**: petabyt/libfuji (fujiptp.h:49, fuji.c:790,858), petabyt/vcam (ops.c:588; smoke:110-117), petabyt/camlib (transport.c:148-235)

### 3. camera hangs on out-of-order partial reads; thumb needs GetObjectInfo first

GetPartialObject pacing/keepalive discipline. The camera tracks bytes-read per object and HANGS (stops answering all object commands) if you (a) start a new object before fully reading the previous, or (b) skip to the end. Recovery/keepalive: interleave fuji_get_events() calls (~5 after a partial read) — event polling is a liveness pump, not just notification fetch. Also: on newer bodies (remote_version > 0x20006, which includes GFX100RF-class) GetThumb blocks FOREVER unless you call GetObjectInfo on the handle first; treat a <100-byte thumb payload as 'no thumbnail'.

**Why**: Directly governs large-download and gallery-thumbnail reliability on modern bodies. If a download is cancelled midway we must drain/reset rather than start the next object, and thumbnails need the GetObjectInfo-first ordering or they deadlock.
**Transport**: SoftAP  **Source**: petabyt/libfuji (jank.c:92-171, fuji.c:622)

### 4. bind to AP iface pre-connect; NODELAY/QUICKACK; power-save off

Subnet-collision + latency fix for SoftAP. Bind the command socket to the camera-AP interface in the post-socket() hook BEFORE connect() (IP_BOUND_IF / SO_BINDTODEVICE) — this is the correct place for our documented 192.168.0.x camera-AP-vs-home-LAN collision. Set TCP_NODELAY (mandatory, Nagle off, or every liveview frame/command pays latency), TCP_QUICKACK, SO_REUSEADDR; do the connect non-blocking with a select() timeout (1-5s) then switch back to blocking. README-level warning: wifi power-save must be OFF or the TCP handshake is 'way too slow'. get_local_ip() trick: UDP-connect a socket to 1.1.1.1:1234 (no packets sent) + getsockname() to learn the outbound-interface IP on a multi-homed Mac.

**Why**: This is our known reconnect/subnet pain area, with the exact socket knobs and the interface-bind hook that IP_BOUND_IF belongs in. TCP_NODELAY-off alone would add latency to every frame.
**Transport**: SoftAP  **Source**: petabyt/camlib (ip.c:50-149), petabyt/vcam (server.c:284-288, README:60-64), petabyt/libfuji (discovery.c:72)

### 5. one GET = all live settings as (code,value) pairs

D212 (EventsList) batched state poll: a single GetDevicePropValue(0xD212) returns {u16 count, then count x [u16 propCode, u32 value]} — EVERY current setting in one round trip. Fuji's own app polls this constantly to render live state. The membership of the list CHANGES with exposure-program mode (aperture-priority vs shutter-priority vs manual return different props). A PTP_CHECK_CODE / empty return means 'no events', treat as success not error.

**Why**: One request snapshots all live camera state instead of N GetDevicePropValue calls — the cheapest possible liveview-HUD/settings refresh, and it preserves the camera's own display order. If we poll properties individually we are doing it the slow way.
**Transport**: SoftAP  **Source**: petabyt/vcam (fuji.c:836-884), petabyt/libfuji (fuji.c:119), malc0mn/ptp-ip (packets_fuji.go:881-914), hkr/fuji-cam-wifi-tool (commands.cpp:452-493)

### 6. echo AppVersion back; prime 902B before PropDesc

Firmware-proof handshake hardening: (1) After OpenSession + SetProp DF01, GET the AppVersion property (0xDF24, and DF28 on XApp) then SET it back to the EXACT value the camera reported — echo-ack, no hardcoded firmware version. (2) Prime GetDeviceInfo (0x902B) ONCE per session before any GetDevicePropDesc, or many property descriptions come back with truncated/empty enum+range forms. (3) OpenSession must start at transaction id 1 (not 0), session incremented first; PTP_PROTOCOL magic for the init packet is 0x8F53E4F2 placed at the FRONT (Fuji reorders vs standard PTP/IP: version, then 16-byte GUID, then UTF-16 name).

**Why**: The echo-ack avoids breaking on GFX100RF firmware updates; the 902B-priming fixes truncated enum lists we'd otherwise see when enumerating properties; the tx-id-1 + front-loaded magic are the two things that most commonly desync a Fuji handshake.
**Transport**: SoftAP  **Source**: malc0mn/ptp-ip (packets_fuji.go:232-297,455-509; docs known-properties:3-7), petabyt/libfuji (fuji.c:490)

### 7. must drain preview via 0x9022 or shutter stays locked

Remote-capture preview-drain foot-gun. Capture is a strict 3-event handshake, not fire-and-forget: after OC_InitiateCapture the camera emits EC_Fuji_ObjectAdded(0xC004) then EC_Fuji_PreviewAvailable(0xC001, Parameter2 = preview byte size); the client MUST then call OC_Fuji_GetCapturePreview(0x9022) to DRAIN the preview buffer, which triggers standard EC_CaptureComplete(0x400D). Skip the drain and the shutter stays locked — subsequent captures are silently accepted but do nothing. (Related: wifi-native capture is 0x100e, and 0x9022 also fetches the just-shot thumbnail over the control channel for an instant review.)

**Why**: If we add wifi remote capture / an intervalometer, a capture loop that hangs after one frame is exactly this. Gives the Fuji-specific event codes 0xC001/0xC004 and the mandatory 0x9022 drain.
**Transport**: SoftAP  **Source**: malc0mn/ptp-ip (packets_fuji.go:157-166,916-984), hkr/fuji-cam-wifi-tool (commands.cpp:403-450)

### 8. 55741/55742 open only after 0x101C; refuse-then-retry

Event/liveview sockets open LAZILY. Ports 55741 (event) and 55742 (liveview) do not start listening until AFTER OC_InitiateOpenCapture (0x101C) runs on the 55740 command channel — so the first connect to them is EXPECTED to be refused; wrap it in a bounded retry (e.g. 10x @ 500ms). Also: 55741 is a real third async channel the vendor app DRAINS around capture (2 async messages before, 1 after) for out-of-band ObjectAdded / state-change pushes — if we only poll we may be missing the camera's own event push. Clean teardown is TerminateOpenCapture(0x1018) using the saved tx-id from the 0x101C that started remote mode.

**Why**: Explains intermittent 'connection refused' on the stream socket (it's a race, not an error) and surfaces a whole async event channel (55741) we likely don't drain.
**Transport**: SoftAP  **Source**: malc0mn/ptp-ip (util.go:145-169), hkr/fuji-cam-wifi-tool (comm.hpp:11-13, commands.cpp:416-447), petabyt/vcam (fuji.c:998-1033)

### 9. 0xFFFF = goodbye; goodbye packet + 2-level kill switch

Orderly-disconnect handling to avoid a stuck camera. (1) 0xFFFF appearing in the RESPONSE-CODE slot is Fuji's nonstandard 'goodbye' — recognise it as an orderly disconnect signal, NOT a generic protocol error. (2) On clean shutdown send the Fuji goodbye packet {0x08,0,0,0,0xff,0xff,0xff,0xff} on the command socket (best-effort); the command socket is also closed by an 8-byte {len=8, 0xffffffff} sentinel. (3) Threaded teardown discipline (liveview thread + control thread): two-level kill switch — operation_kill_switch ('don't start new ops') distinct from io_kill_switch ('socket is dead'); set operation switch, take mutex, re-check io switch, optionally CloseSession, then set both. Plus 'command ignored' auto-retry: a read returning 0 bytes -> resend the whole command exactly once before escalating.

**Why**: Reduces the camera being left in a state that forces a power cycle, and gives a race-safe disconnect model for our concurrent liveview+control paths. The 0xFFFF-is-goodbye rule prevents surfacing a normal teardown as an error.
**Transport**: SoftAP  **Source**: petabyt/camlib (lib.c:161-233, error.c:6-40), petabyt/libfuji (fuji.c:53,648,695), petabyt/vcam (server.c:284-288)

### 10. secure status-read/0x20-ack; reconnect by serial not MAC

BLE secure-firmware handshake + reconnect for July-2025+ GFX100RF firmware (the 'v4.1gfx secure+' profile). Handshake: connect -> LESC secureConnection() bond -> READ status char f557d96b-...(on pair svc 123d8f06-...) = 4 bytes -> ACK by writing back {status[0],status[1],status[2],0x20} (echo first 3, force 4th to 0x20; e.g. 0x07960000 -> 0x07960020) -> write device-id string to IDENT char 85b9163e-... -> subscribe two batches of 6 indications/notifications -> write uint16 geotag sync interval (=10) to c95d91ae-... (this write MUST succeed) -> grab shutter char 7fcf49c6-... (shutter = two writes: {0x01,0x00} then param: press {0x02,0x00}/release {0x00,0x00}/focus {0x03,0x00}). RECONNECT: you CANNOT connect by stored MAC — the camera re-advertises with a rotating resolvable address; re-scan up to 60s and match the 5-byte serial inside advertisement manufacturer data (company 0x04d8/0x04cb) while it advertises pair svc 123d8f06. Advertised service a9d2b304-....

**Why**: This is exactly the secured pairing our BLE handoff must survive on current firmware, with the non-obvious status-read/0x20-ack step. And the MAC-won't-work reconnect is a concrete fix for BLE reconnect flakiness if we store a CBPeripheral/MAC. BLE-ONLY — flagged.
**Transport**: BLE-only (flag)  **Source**: gkoh/furble (FujifilmSecure.cpp:55-213, .h:63-110), tiredboffin/fffw (gatt-a1f282.yaml, gatt-profiles-map.csv)

### 11. 0xD16E tells/possibly sets USB personality

USB personality detection (and possible programmatic mode switch). USBMode property 0xD16E: 5 = USB Tether Shooting (live settings yes; slot block present but unadvertised), 6 = USB Raw Conv/Backup (no live settings; slot block yes), 8 = X Webcam; absence of the property => Card Reader. SetUSBMode is 0xD15D. Vendor 0x04cb; PID 0x2d7 = RawConv/Tether. If 0xD16E is writable (untested on GFX100RF) we could switch the camera into RAW CONV mode ourselves instead of asking the user to change CONNECTION MODE by hand — which currently gates the whole iOS slot-write flow. Card-reader mode advertises only 5 useless properties; iOS ImageCaptureCore additionally DROPS any unadvertised property with 0x200A before it reaches the camera.

**Why**: Deterministic way to know which USB personality booted (don't send tether commands to a card reader), and a lever that could remove a manual user step. Ties directly to our custom-slot / FujiRecipe work.
**Transport**: USB  **Source**: petabyt/libfuji (fuji_usb.c:116), petabyt/vcam (usb.c:156-181), Junsudo/fuji-ptp-notes (README:78-111,157)

## Quirks to remember

- compressed_size is a FAKE ~100KB (0x19000) unless D227(EnableCorrectFileSize)=1 is set right before GetObjectInfo/GetPartialObject; and it SATURATES to 0xffffffff for files >4GB. Never trust it for progress/allocation — drive GetPartialObject until a short read signals EOF.
- The camera HANGS (stops answering all object commands) if you start a new object before fully reading the previous one, or skip to the end. Interleave event polls as a keepalive during downloads; drain/reset before starting the next object if a download is cancelled.
- On newer bodies (remote_version > 0x20006, i.e. GFX-class) GetThumb blocks FOREVER unless GetObjectInfo is called on the handle first. Treat a <100-byte thumb payload as 'no thumbnail'.
- 0xFFFF in the RESPONSE-CODE slot is Fuji's nonstandard 'goodbye' — an orderly disconnect, not a protocol error. Don't surface it as a failure.
- Event and liveview sockets (55741/55742) do NOT start listening until AFTER OC_InitiateOpenCapture(0x101C) on 55740 — the first connect is expected to be refused; retry with backoff, don't error.
- GetDevicePropDesc returns TRUNCATED enum/range forms unless GetDeviceInfo(0x902B) is called once per session first. Prime it during connect.
- Remote capture LOCKS the shutter until you drain the preview buffer via 0x9022 GetCapturePreview — subsequent captures are silently accepted but do nothing.
- Some bodies REJECT absolute F/SS/EV property writes and only accept relative step opcodes 0x902C/D/E; expose absolute values via a converge-by-stepping loop with an overshoot guard.
- AccessDenied(0x2013) on gallery means the XApp import prelude (0x9050-0x9056 + D620/D621) ran out of order. DeviceBusy(0x2019) is overloaded: friendly-name mismatch OR connect timeout. 0x201D = wrong protocol version (must be 0x8F53E4F2).
- 0x201C InvalidDevicePropValue is often NOT a bad value — another setting disabled the target: highlight/shadow refused while D-Range priority ON; Clarity refused on HEIF (switch to JPEG first); mono colour axes refused unless film sim is Monochrome/ACROS; colour-temp refused unless WB mode = colour temperature. Write film simulation FIRST (it resets tone/colour).
- ISO auto = 0x80003200 or 0xFFFFFFFF; extended/emulated ISO sets high-word 0x4000, auto-cap sets 0x8000. Shutter bulb/auto = 0xFFFFFFFF; aperture = f-number x100 with 0xFFFF = auto. Masking naively shows wrong ISO for L/H and wrong shutter for bulb.
- Orientation is delivered as an ASCII string in the ObjectInfo keyword tail ('Orientation: 8' = 270deg portrait), not as an EXIF tag. Fuji ObjectInfo is also a reordered 208-byte struct (variable data at offset 52) — a generic PTP parser misreads it.
- For RAF, GetThumb returns the file's embedded EXIF thumbnail, which is a DIFFERENT image from the RAF's embedded full-size preview JPEG.
- wifi power-save must be OFF or the SoftAP TCP handshake is 'way too slow'. TCP_NODELAY is mandatory (Nagle off) or every liveview frame/command pays latency.
- On our own GFX100RF, SoftAP bulk image download never completed reliably from macOS — prefer USB or the infra-tether (camera-joins-network) path for large transfers.
- BLE secure-firmware (July-2025+, GFX100RF) reconnect CANNOT use a stored MAC — the camera re-advertises with a rotating resolvable address. Re-scan and match the 5-byte serial in the advertisement manufacturer data. Pairing token/auth is a small per-APP persistent secret (XApp and Camera Remote keep separate tokens for the same body).
- USB personality is gated by CONNECTION MODE and reported by 0xD16E (5=Tether, 6=RawConv, 8=Webcam, absent=CardReader). iOS ImageCaptureCore silently DROPS any property the camera hasn't advertised (returns 0x200A before it reaches the camera) — a write that works on macOS fails on iPhone with the camera never involved.
- High-ISO NR (0xD1A1) is non-linear AND non-monotonic (+2 encodes as 0x0000, 0 as 0x2000); signedness is not derivable from the property code (0xD043 is INT16 while its whole block is UINT16). Use lookup tables, never formulas.
- The slot cursor 0xD18C is sticky across sessions and unplug, and reports the written value rather than the slot the body is on — once touched you can no longer read which C-slot the body actually shows. 0xD1A5 in the slot block is unidentified (reads 7 everywhere) — treat as reserved, don't clobber it when iterating the block.
- image_format 0xD018 always reports 'RAW+FINE/NORMAL' even in pure-RAW mode — you cannot detect pure-RAW when tethered. Highest quality offered in remote mode is Fine+RAW (no RAW-only).

## Full catalogue

Curated for FujiWirelessMac (GFX100RF, XApp/secure-firmware body). Transports we own = USB + camera SoftAP; BLE handoff+shutter partly owned; infra-tether not owned. Each entry: what it is, what to do, [reachability], source(s). "PLAUSIBLY NEW" = not obviously in our current surface. Deduped across the 9 repos.

================================================================
A. GALLERY / OBJECT DOWNLOAD  (highest concentration of actionable, in-transport wins)
================================================================
A1. XApp import prelude 0x9050-0x9056 + D620/D621 — see shortlist #1. Strict gated sequence, AccessDenied(0x2013) if out of order; handle 0x10000001 sentinel; 0x9053 params (0,0x7530); D621 handles are newest-first and must equal D620 count. [SoftAP] PLAUSIBLY NEW. libfuji + vcam.

A2. compressed_size is fake / saturates — see shortlist #2. D227=1 to unfake, toggle around GetObjectInfo/GetPartialObject; 0xffffffff sentinel for >4GB, short-read==EOF; D226 for a 400-800KB quick-preview download. [USB+SoftAP] libfuji + vcam + camlib.

A3. Partial-read pacing + thumb deadlock — see shortlist #3. Don't start a new object before draining the current; poll events as keepalive; GetThumb needs GetObjectInfo first on remote_version>0x20006 (GFX-class); <100B thumb = none. [SoftAP] libfuji.

A4. Streamed download with auto spill-to-disk (fudge). Accumulate chunks in RAM but the moment buffer+chunk (or total) exceeds a MAX_BUFFER threshold, open a file, flush, and stream the rest to disk; small JPEGs finish in-RAM and decode directly. Completion = data null/empty OR offset+size>=total. Cancel path deletes the partial. Cleaner than branching on file size up front; the running per-chunk byte/time doubles as the transfer-rate UI (Mbps = nBytes*8/timeMs). [any] PLAUSIBLY NEW (esp. for GFX RAW/video OOM safety). fudge Viewer.kt:122-231.

A5. Virtualized gallery loader (fudge). Objects start as null placeholders sized to file count; a background worker services a LIFO queue (fetch most-recently-scrolled first), de-dupes visible indices, fetches thumbnail BEFORE metadata, backfills by recency when idle, and frees oldest thumbs on memory pressure. invalidThumbnail/invalidMetadata flags stop re-requesting objects the camera can't thumbnail. Also ±1 neighbor thumbnail prefetch for instant swipe. [any] PLAUSIBLY NEW. fudge Gallery.kt:203-370.

A6. Chunk sizing constants (vcam, ground-truth). Server clamps any GetPartialObject to 16 MiB (PTP_MAX_PARTIAL_OBJECT_CHUNK); GFX 'large JPEG' cutoff FUJI_GFX_CHUNK_SIZE=0x00C00020 (~12.6MB); prop D235 CompressionCutOff reads 0x00bfffe0 on GFX100II. Camlib downloads in 1MB windows, stops on short read. Use for tuning our chunk size. [any] vcam ops.c:15,461-495.

A7. Trust the camera's native object order (fudge). StorageInfo reports itemsSortedBy; gallery only REVERSES indices when user sort differs from camera-native — never re-fetches to sort. Wifi has no GetObjectHandles: synthesize handles 1..N from the event-reported ObjectCount. Folders are hidden (object count = total-1). [SoftAP] fudge + libfuji.

A8. RAF thumbnails: use the EXIF thumb, not the preview JPEG. For RAF, GetThumb returns the file's embedded EXIF thumbnail, which DIFFERS from the RAF's embedded full-size preview JPEG. If GetThumb is unavailable (e.g. PC-AutoSave path), libfuji does incremental EXIF extraction: GetPartialObject a 0x4000 window from offset 0, run a resumable EXIF/RAF parser that lazily requests more bytes until it finds JPEGInterchangeFormat(0x0201)/Length(0x0202), then fetch just the thumb; RAF header_len is at offset 0x54 of the 'FUJIFILMCCD-RAW' header. [any] vcam ops.c:48-86 + libfuji exif.c/fuji.c:543.

A9. Orientation is a string, not EXIF. Fuji smuggles orientation into the ObjectInfo trailing keyword field as ASCII 'Orientation: 8' (=>270deg portrait) / 'Orientation: 1'. Parse the tail string to rotate gallery items instead of opening EXIF. Note Fuji ObjectInfo is a REORDERED 208-byte struct (variable data still starts at offset 52); a generic PTP ObjectInfo parser misreads it. Which layout is used keys off GetObjectVersion (DF22). [any] libfuji + vcam + hkr.

================================================================
B. LIVEVIEW
================================================================
B1. Frame de-framing offsets (consensus across 3 repos). On 55742 each frame = 4-byte length; the JPEG (SOI ff:d8) begins at byte offset 18. Header layout: u32 length, u32 zero/frame_no, then bytes ending in a magic (0xfe 0x7f per libfuji). NOTE two documented framings — libfuji reads an 18-byte header whose first u32 is TOTAL length INCLUDING the 18 header bytes; hkr/ptp-ip describe a 14-18 byte header then JPEG at offset 18 with a monotonic 1-byte frame counter that wraps at 0xFF. Whichever, slice data[18:]. The frame counter lets us detect dropped frames and measure real delivered FPS — a cheap stream-health metric. [SoftAP] libfuji fuji.c:890, hkr main.cpp:220, ptp-ip packets_fuji.go:511-543.

B2. Decode-time downscale (fudge). Decode liveview JPEG straight into the destination surface with scale_num/scale_denom (DCT-domain downscale — nearly free, avoids full-res decode) and out_color_space=RGBA to write RGBA directly, no intermediate bitmap / separate scale pass. macOS analog: request a reduced-size decode (vImage/CoreGraphics). Clamp any decoded image against the max GL/texture size to avoid OOM on full-res GFX frames. [any] PLAUSIBLY NEW. fudge liveview.c:490-534, main.c:95-113.

B3. Low-rate state poll DECOUPLED from the frame stream (ptp-ip). Frames arrive on one channel; camera state (for a viewfinder HUD) refreshed on a separate 1Hz ticker via D212. A timed-mutex (try_lock ~10ms) serializes the liveview render thread against control commands so click-to-focus never races a PTP transaction on the shared socket. [SoftAP] ptp-ip command_liveview.go + hkr main.cpp:86.

B4. Liveview lifecycle (libfuji XApp branch). XApp liveview entry differs from legacy: SetProp CameraState(0xDF00)=6, ClientState(0xDF01)=22, then GET then SET the unknown 0xDF2A (echo its value back). Tear down via TerminateOpenCapture(0x1018). First few liveview frames may return NotReady on some vendors — tolerate/retry at spin-up rather than erroring. [SoftAP] libfuji fuji.c:661, camlib canon.c (not-ready pattern).

================================================================
C. REMOTE CONTROL & CAPTURE  (only relevant if we add remote shooting)
================================================================
C1. Preview-drain capture foot-gun — see shortlist #7. 3-event handshake, must call 0x9022 to unlock next shot. [SoftAP] ptp-ip.

C2. Relative-only exposure opcodes + convergence loop (consensus). Vendor step ops bypass property writes: 0x902C StepShutterSpeed, 0x902D StepAperture (one 1/3 stop), 0x902E StepExposureBias, payload = direction {1=inc/0=dec,0,0,0}. Some bodies (e.g. X-T100) REJECT absolute aperture writes and only accept relative steps. Absolute-set-via-relative algorithm: read status, send one step toward target, loop until value==target OR value stops changing (hit limit) OR required direction flips (overshoot guard). Prop 0xd028 (f_ss_control) reports saturation (0 both adjustable, 1 SS at limit, 2 aperture at limit, 3 both) to grey out a dial and terminate the loop. [SoftAP] hkr commands.cpp:289-308 + main.cpp:407-515, ptp-ip, camlib(fuji), vcam.

C3. Two-phase shutter state machine (camlib generic). pre_take = RemoteReleaseOn(1) (half-press, wait_for_response=10s for AF); take = RemoteReleaseOn(2) (full, wait 3s) then Off(2), Off(1). Bulb = On(1)+On(2) to start, Off(2)+Off(1) to stop. Models focus-vs-release as separate user events with per-phase timeouts. [any] camlib generic.c:85-113.

C4. AF-by-tap grid (hkr). 0x9026 SetFocusPoint payload (y,x,0x02,0x03) on an integer grid, 0x9027 unlock; requires AF-S not manual. Grid size is per-model and NOT queryable (hardcoded 13x7 on X-T100). Read back current point from 0xD17C packed x=val>>8,y=val&0xff; focus_lock 0xD209. UI: draw requested (grey) vs actually-locked (white) box on the feed. [SoftAP] hkr commands.cpp:278-287.

C5. Video record (hkr). 0x9020 start / 0x9021 stop — STOP must echo the uint32 message-id of the START frame as its payload. Gated by recmode_enable 0xD019; movie_iso 0xD02B, movie_remaining_time 0xD22A separate. [SoftAP] PLAUSIBLY NEW. hkr commands.cpp:379-401.

================================================================
D. PROPERTIES & VALUE ENCODING  (validation + correct decode)
================================================================
D1. ISO / shutter / aperture bit-packing (consensus, get these wrong and you show garbage):
   - ISO/ExposureIndex (0xD02A): low bits = numeric ISO; bit15/high-word 0x4000 = extended/emulated (L100/H51200 — render 'L' if <200 else 'H'), 0x8000 = auto-with-cap (render 'S<n>'), 0xFFFFFFFF = plain Auto; sentinel 0x80003200 = ISO-AUTO in event dumps. Switching auto<->manual changes which fields the state dump returns.
   - Shutter (0xD240/0xD219): bit31 = subsecond flag, low 28 bits = milli-units; subsecond -> 1/(v/1000)s else v/1000 s; 0xFFFFFFFF = bulb/'----'.
   - Aperture (0x5007): f-number x100 (0x015E=f/3.5); 0xFFFF = auto/'---', 0 = Auto.
   - Exposure comp (0x5010): signed int16, /1000 = EV; render thirds (|frac|>0.4 => 2/3 else 1/3).
   [any] hkr settings.cpp, ptp-ip packets_fuji.go:42-52, vcam fuji.c:1004-1028.

D2. Non-linear / signed traps (from OUR OWN notes — silent corruption). High-ISO NR 0xD1A1: +4=0x5000,+3=0x6000,+2=0x0000,+1=0x1000,0=0x2000,-1=0x3000,-2=0x4000,-3=0x7000,-4=0x8000 (NOT a formula — +2 encodes as zero). Signedness is NOT derivable from the code: 0xD043 (flash comp) is INT16 while every other flash-block prop is UINT16. INT16 set: 0x5015,0xD008,0xD00B,0xD00C,0xD031,0xD032,0xD043,0xD104,0xD320,0xD321 + slot twins 0xD193/D194/D19A/D19B/D19D/D19E/D19F/D1A0/D1A2. [any] Junsudo/fuji-ptp-notes.

D3. Generic PropDesc decoder (camlib/ptp-ip). Parse GetDevicePropDesc/902B generically instead of hardcoding: propCode(2),dataType(2),getSet(1),factoryDefault(N),current(N),FormFlag(1) then Range{min,max,step} or Enum{u16 count, values[]}; data-type size table 1/2/4/8 (signed if odd). 902B returns this struct repeated, each prefixed by a u32 length; a 12-byte container header precedes. Cache the enum/range and REJECT illegal set-values locally before hitting the wire (EOS AvailListChanged pattern). Strings are UTF-16LE, length = chars+1, empty = single 0x00; sanitize control chars on read. [any] camlib data.c:174-339, ptp-ip packets_fuji.go:798-914, hkr commands.cpp:133-262.

D4. Value dictionaries for recipe/UI validation (libfuji fp + hkr + our notes). Film sim enum incl GFX-era values: 16 ETERNA, 17 Classic Neg, 18 Bleach Bypass, 19 Nostalgic Neg, 20 REALA ACE, 12 ACROS, 13/14/15 ACROS+Ye/R/G. WB: 2 auto,4 daylight,6 incandescent,32769-71 fluor1-3,32774 shade,32775 colour-temp,32800 auto-white-priority. D-Range priority 0 off/1 weak/2 strong/32768 auto. Grain 1 off/2 weak-small/3 strong-small/4 weak-large/5 strong-large. EV encoded as millis (+1EV=1000, -1/3EV=0xfffffeb3 two's-complement). Highlight/Shadow tone ranges depend on processor: GFX100RF is X-Processor 5 (IOPCode & 0x00ffff00 == 0x00179500) => half-step +4..-4; wrong table => clamped/rejected. [any/USB] fp data.c, hkr capabilities.cpp, our notes.

D5. Big property/opcode reference maps to name unknown log codes (~250 each): libfuji fujiptp.h:200-414, vcam fujiptp.h:152-382, ptp-ip docs, hkr capabilities.hpp. Notables we may not surface: LensNameAndSerial(0xD36D), LensFNumberList(0xD38D)/FocalLengthList(0xD38E)/ZoomCaps(0xD38C), FocusLimiter(0xD390), LensISSwitch(0xD346), CropAreaFrameInfo(0xD17E), FrameGuideGridInfo(0xD375-8), ShotCount(0xD154)/TotalShotCount(0xD310)/ShutterExchangeCount(0xD155), BatteryInfo1/2(0xD36A/B), device_error(0xD21B), image_space_sd(0xD229 shots remaining), movie_remaining_time(0xD22A). WiFi opcodes 0x9020-0x9042 (movie, zoom step/start/stop, S1 lock/unlock, CancelInitiateCapture 0x9030). [USB+SoftAP].

================================================================
E. RECONNECT / ERROR RECOVERY
================================================================
E1. Lazy event ports + retry dialer — see shortlist #8. [SoftAP] ptp-ip + hkr.

E2. Orderly-disconnect + threaded teardown — see shortlist #9 (0xFFFF goodbye, goodbye packet, 2-level kill switch, command-ignored resend-once, wait_for_response per-op countdown default ~1, bump to 255/10s for slow ops). [SoftAP+USB] camlib + libfuji.

E3. FailReason disambiguation (ptp-ip, for actionable UX copy). 0x2013 AccessDenied = import prelude out of order (fix ordering). 0x2019 DeviceBusy is OVERLOADED: either stored friendly-name mismatch (camera shows 'change' to accept a new name) OR camera timed out ('retry' + resend InitCommandRequest). 0x201D = wrong protocol version. Pairing-rejection has an exact 8-byte sentinel to the hello: {05 00 00 00 19 20 00 00} = 'press OK/Change on camera' (device_name IS the client identity; OK press only needed first time). [SoftAP] ptp-ip packets_fuji.go:168-177, hkr commands.cpp:324-330.

E4. Property-error playbook (OUR OWN notes, USB slot work). 0x200A DevicePropNotSupported = prop not in advertised list (change CONNECTION MODE, or iOS ImageCaptureCore dropped it). 0x201C InvalidDevicePropValue = out of range OR disabled by another setting (see quirks: film-sim/D-range/HEIF/WB deps). 0x2002 InvalidObjectHandle from GetDevicePropDesc in RAW CONV mode while GetDevicePropValue STILL WORKS — don't abort, read the value and skip the description. 0xA001 vendor = slot-name too long, shorten + read back. [USB] Junsudo/fuji-ptp-notes.

E5. Firmware PTP status tables to classify retry-vs-give-up (fffw). Transient (retry): BUSY 0x04, WAIT/STANDBY 0x05, E_WAIT/E_BUSY/E_REMAIN bitmask. Permanent (give up): SUPPORT (unsupported) 0x03, INVALID 0x02, VALUE 0x01. STORE_FULL 0x06/0x10 = card full. Richer than treating every non-OK response the same. [any] fffw libptp.h/err_lib_ptp.h.

================================================================
F. USB-SPECIFIC (raw conv, slots, backup) — directly feeds FujiRecipe / custom-slots
================================================================
F1. USB personality detect / possible mode switch — see shortlist #12 (0xD16E, 0xD15D). [USB].

F2. USB Raw Conversion end-to-end (libfuji + vcam + our notes). Detect USBMode==6; upload RAF as ObjectInfo format 0xf802 named 'FUP_FILE.dat' via SendObject2(0x900d); bump max_packet_size to 261632 during the send (what Win11 does) then restore 512; GET the d185 profile from 0xD185, merge settings, SET back, StartRawConversion(0xD183)=0, poll GetObjectHandles until the processed JPEG (handle 5, DSCF0000.jpg) appears (fires FreeSDRAMImages D20E=0), GetObject, DeleteObject. Vendor send-object aliases: 0x900C SendObjectInfo, 0x900D SendObject2 (may arrive 0-param, handle implicit), 0x901D SendObject. [USB] libfuji fuji_usb.c:288-329, vcam fs.c, our notes.

F3. d185 RawConvProfile wire format (libfuji fp — ready-made encoder/decoder). u16 n_props(0x1d), u8 string-len, IOPCode as UTF-16 hex chars, zero-pad to offset 0x201, then 0x1d LE u32 property values in a FIXED order (ShootingCondition,FileType,ImageSize,ImageQuality,ExposureBias,DynamicRange,WideDRange,FilmSim,Grain+Size,Chrome,WB...,Highlight,Shadow,Color,Sharpness,NR,LensModOpt,ColorSpace,BlackImageTone,ColorChromeBlue,MonoColorRG,Clarity,...). GrainEffect+GrainEffectSize are packed into ONE u32 (large size adds +2 offset). Camera quirk: always emits exactly 601 bytes with n_props=0x1d even when it should be 0x16/0x17; X Raw Studio writes 629 bytes. This is a BULK 'send whole recipe in one blob' write path (0xD185) — an alternative to register-by-register slot writes; note FileType and ColorSpace are SEPARATE fields here (relevant to the disputed 0xD1A4). [USB] fp d185.c:292-323, our notes README:324.

F4. Slot block model (OUR OWN notes — canonical for GFX100RF slots). C1-C7 mirror every picture setting via a SECOND property block 0xD18E-0xD1A5, addressed by sticky cursor 0xD18C (write 0xD18C=4 then 0xD192=17 sets C4 film sim). Bidirectional slot<->live map exists (0xD192=live 0xD001, 0xD190=0xD007, tone 0xD19D/E=0xD320/1, sharpness 0xD1A0=0x5015, clarity 0xD1A2=0xD032, etc.). Write ORDER matters: cursor -> film sim FIRST (changing it resets tone/colour) -> D-Range priority OFF (else highlight/shadow refused 0x201C) -> remaining -> slot name last (0xD18D writes to wherever cursor points; silently truncates, read back). 0xD1A5 unidentified, reads 7 everywhere — treat reserved, don't clobber in a loop. Alt path 'CUSTOM SETTING AUTO UPDATE' + tether writes the SHOWN slot without RAW CONV (avoids the iOS mode-change prompt). [USB] Junsudo/fuji-ptp-notes.

F5. Settings backup/restore over USB (libfuji + vcam). ObjectFormat 0x5000 with empty filename: SendObjectInfo(0x5000,'') then SendObject writes the .dat; GetObjectInfo(0)+GetObject(0) reads the blob back (<100KB; real dumps shipped: GFX100S ~13948B, X-H1 ~5628B). A 'clone all settings' feature we don't have. [USB] PLAUSIBLY NEW. libfuji fuji_usb.c:173-202, vcam fs.c:138-203.

F6. USB descriptor/interrupt-EP shape (vcam, for our ImageCaptureCore/libusb path). GFX/X: iface class 6/sub 1/proto 1 (PTP), EP1 OUT bulk 512, EP1 IN bulk 512, EP2 IN interrupt 32 bytes bInterval 11 (the async event channel over USB). Vendor 0x04cb, X-H1 PID 0x02d7. Win11 MTP quirk: deviceinfo data phase is 512+11 bytes across 3 IN reads; responding too early triggers a CANCEL(0x64) + GET_DEV_STATUS(0x67) storm. [USB] vcam fujicard.txt + notes.

================================================================
G. STATUS / TELEMETRY (feature ideas; several BLE-only)
================================================================
G1. Battery percent is one call: GetPropValue(0xD36A / BatteryInfo1). But battery_level 0xD242 has TWO encodings by model: 4-step (critical/1bar/2bar/full = 1-4) vs '126S' 6-value (6-11) — map both; GFX100RF uses a large battery, confirm which it reports. [USB+SoftAP] libfuji fuji_usb.c:245, hkr settings.cpp:115-126.

G2. Camera health 'vitals' JSON over BLE (fffw). Shutter actuation split front/rear mechanical + electronic, mech upper-limit 500000, CMOS thermal-exposure counters, dust-reduction/sensor-cleaning datetimes, battery age, EVF/GPS seconds, error_log. Works without joining wifi. A whole 'camera health' view. [BLE-only — flag] PLAUSIBLY NEW. fffw vitals.json.

G3. Per-shot activity log 'XLOG' over BLE (fffw). Plaintext records: POW-ON/OF (TC total-shot counter), STL-CP still-capture with AFA/ISO/DR/FSM(film-sim)/IQL/ISZ/SS/FN/EPM per shot, LNS-OF lens attach w/ model+serial. Essentially shot-EXIF over BLE for a shot journal, no image download; gated by 13 activity_flags. [BLE-only — flag] PLAUSIBLY NEW. fffw activity-*.LOG.

================================================================
H. TESTING / TOOLING (offline dev without the camera)
================================================================
H1. Stand up vcam as a local fake GFX (vcam). A camera-side responder spoofing XApp/Camera Connect over TCP 55740 that drives the full import path; ships a python smoke test asserting each prelude step, a --dump COMM_DUMP of all traffic, and a >12MB JPEG fixture built by padding JPEG COM (0xFFFE) segments to exercise large-file chunking. We could CI-test our client against fuji_gfx100_ii with no hardware. Complements our existing mock. [any] vcam README + smoke-gfx100ii.py.

H2. Emulate at the TRANSPORT boundary (camlib + libfuji). camlib's tests talk to a libusb-level virtual camera so the ENTIRE real stack (packet build/parse/retry/mutex) runs — incl a 100-thread stress test and a random-size(1..1000) checksum round-trip on a test opcode. libfuji forks vcam over TCP and runs its suite against 8 emulated bodies + captured golden logs (per-model DF21-DF31 version values are ready fixtures to make our mock behave like a specific body). adb-broadcast headless connection entry (fudge) is a clean CI hook. [any] camlib test.c, libfuji cli.c/tester.c, fudge Intents.kt.

H3. Offline forensics: comm_dump + pcap decoder (camlib). Add a comm_dump FILE* to our transport to log every read/write for reproducible bug reports; camlib's dec.c parses USBPcap AND ethernet pcap into a COMMAND/DATA/RESPONSE transaction log with a brute-scan fallback that recovers framing by filtering on vendor nibble (0x10/0x90/0x91/0x92/0x98 cmd/data, 0x20 response). Wireshark recipes (hkr): isolate real control traffic with 'data.data[6:2]==15:10' (drops the D212 status-poll spam); segment MJPEG with tcp.port==55742 && data.data[18:2]==ff:d8. [any] camlib dec.c, hkr README.

H4. Auto-generate opcode name tables (camlib stringify.py). Regex-scan the constants header for #define PTP_*_NAME and emit a {type,vendor,name,value} table so verbose logs print names not hex. Near-zero maintenance. [any].

H5. In-app fake camera (furble FauxNY / fudge dummy module). A real Camera subclass behind a settings flag that does NO IO — connect() animates 0->100, shutter/geo just log — so the whole UI + reconnect + intervalometer runs on-device with zero hardware. [any] furble FauxNY.cpp, fudge libdummy.

================================================================
I. TRANSPORTS WE DON'T OWN — flagged, lower priority for now
================================================================
I1. WIRELESS TETHER SHOOTING FIXED / PC AutoSave (infra Wi-Fi, camera joins the house network — NOT SoftAP). [infra-tether — flag] Role-reversed: the CAMERA dials into us. From OUR OWN notes + libfuji: computer listens TCP 51560, UDP-broadcasts 51562 'DISCOVERY * HTTP/1.1' with 'SERVICE: PCSS/1.0'; camera connects to 51560 announcing DSC/CAMERANAME/DSCPORT; computer answers '200 OK', closes, reconnects on the announced port and speaks Fuji PTP. Port is 51560 NOT 55740. libfuji hardcodes the broadcast to 192.168.1.255 (a BUG — derive it from the interface, matters on 192.168.0.x). This is the ONLY reliable wifi RAF path on older bodies and a candidate for GFX100RF given our finding that SoftAP bulk download is unreliable on this body. Also note the tether transport behaves like USB PTP: OpenSession returns immediately, no ClientState FSM, forces ALL uploads, delete-after-download, and disables USB while active. [infra-tether] Junsudo/fuji-ptp-notes EXPERIMENTS:95-129, libfuji discovery.c, vcam ssdp.c.

I2. PC AutoSave discovery grammar (vcam/libfuji, older bodies): HTTP-like text over UDP, ports 51540 notify/51541 connect/51542 register; camera broadcasts 'DISCOVER <name> ... SERVICE:PCAUTOSAVE/1.0', PC replies NOTIFY 'IMPORTER <name>'. Distinct from the PCSS tether above. [infra-tether — flag].

I3. BLE handoff refinements we may lack (furble/fffw/our notes) beyond the secure handshake in shortlist #10: BLE->WiFi handover reads SSID from char 0xbf6dc9cf and password from 0xe809256a (NOTX svc 0x4e941240), writes {0x04,0x00} to trigger, watches indication for status (1=ready, 0=busy don't connect, 0xff=timeout). Geotag is PULL-based: camera notifies {0x01,0x00} on GEOTAG_UPDATE asking for a fix; we answer with geotag_t {int32 lat*1e7, int32 lon*1e7, int32 alt(m), 4 pad, u16 year,u8 month/day/hour/min/sec}. WAKE-FROM-STANDBY (our own, GFX100RF-specific, verified): in 'Bluetooth during power off' the camera refuses startCameraWiFi with 0x0080 (busy) — write 0x01 to char 0F36EC14 (svc 3B46EC2B), wait ~1.5s, then startCameraWiFi accepts (0x0180). Persist a per-camera reconnect record: uniqueId + opaque module-owned aux blob (perfect for the Fuji paired-client token) + BSSID for fast AP reacquire (fudge). [BLE-only — flag].

================================================================
COVERAGE / CONFIDENCE NOTES
================================================================
- Most B/C/D/E items are cross-validated across 3-5 independent repos (framing, D212, ISO packing, relative-step ops, handshake magic) — high confidence. A1/A2/A3 confirmed by libfuji AND vcam (vcam is the closest thing to a GFX100II reference implementation).
- GFX100RF-specific ground truth is thin outside our own fuji-ptp-notes and fffw's captured GATT for fw 0110. Version props: vcam has GFX100II (DF21=4,DF22=5,DF24=0x2000c,DF25=5) as the nearest analog — treat as a starting point, not confirmed for GFX100RF.
- Liveview header length (18 vs 14) is the one genuine inconsistency across sources — verify against a real GFX100RF capture before trusting either; slicing at offset 18 is safe for the JPEG start regardless.
- 0xD1A4 (colour space vs JPEG/HEIF select) is disputed; 0xD1A5 is unknown. Don't trust either without probing.

## Coverage gaps

Strong, cross-validated coverage of SoftAP framing/handshake, D212 state poll, object-download correctness (D227/4GB), liveview de-framing, relative-step exposure control, and value encodings — most confirmed by 3-5 independent repos, with vcam as the nearest GFX100II reference implementation. GFX100RF-specific ground truth is thin beyond our own fuji-ptp-notes and fffw's captured GATT (fw 0110): version props (DF24/DF25/DF28), the exact 902B enum sets, and the liveview header LENGTH (sources split 14 vs 18 bytes) should all be verified against a real GFX100RF capture before trusting. The USB slot/recipe surface (0xD18E-0xD1A5, 0xD185 blob) is well documented by us but 0xD1A4 (colour space vs JPEG/HEIF) is disputed and 0xD1A5 unknown. Not investigated here because out of our transports: infra-tether (PCSS 51560 / PC AutoSave 51540-2) and the full BLE health/activity-log surface are catalogued but flagged as future work. No repo covers CoreMediaIO/DAL virtual-camera output on macOS (only a Linux v4l2loopback analog in hkr) — that remains a green-field product direction to scope separately.
## Repos discovered 2026-09-02 (beyond the original 9)

Found by `gh search repos` + web on the second pass; the first sweeps searched by
opcode/port markers only and never saw these. Priority as judged by the discovery
agent; all mirrored (shallow, pinned SHA) for the clean-room build.

Wi-Fi / PTP-IP / XApp-era (bear directly on the SoftAP session):
- nongxl/fujifilm_camera_remote — ESP32-S3 Wi-Fi PTP/IP remote WITH live view, C++, ships a (Chinese) protocol document
- gphoto/libgphoto2 — camlibs/ptp2: reference Fuji USB tether AND Fuji PTP/IP (`fujiptpip.c`)
- tengelmeier/mtp-tools — Lua Wireshark dissector that decodes the Fuji PTP-over-IP framing
- yabadabu/mini_fuji — dependency-free C framework (+Node/Godot bindings) to discover/control a Fuji over Wi-Fi
- jacobh/fujifilm-wifi-client-rs — small 2018 Rust client for the legacy Camera Remote protocol (192.168.0.1:55740)
- petabyt/fudge-legacy-android — predecessor of libfuji; lib/fuji.c holds the older Wi-Fi implementation
- androidok/Frameport — Android companion for X/GFX (X-T5 first) with a protocol write-up
- missuo/Koko — Swift BLE geotagging driver; XApp-era BLE pairing
- fujihack/fujihack — firmware RE; firmware-side PTP handler structures
- antonyshyn/OpenXWebcam — macOS Swift raw-USB-PTP live view using vendor props (D173/D1xx); USB but same liveview props

USB recipe / slot / X RAW STUDIO protocol (relevant to ~/FujiRecipe):
- eggricesoy/filmkit (431★, WebUSB TS, USB RAW CONV. opcodes 0x900C/0x900D…), macnow/filmkit-daemon (Go port)
- ILFforever/fujifilm-ptp-recipes (C1–C7 docs: 0xD18C selector, 0xD18E–0xD1A4 block), ILFforever/FujiSync (Android)
- AlPeFe/fuji-ptp-core (Rust) + AlPeFe/fuji-ptp-android, sazonovanton/FujiBanks, parth181195/kata (Flutter/libusb), po4yka/fuji-cli (Rust, X-T5, long research doc), petabyt/fp (D185 profile parser)
- gosku/Filmcase (Django, `recipe_ptp_vectors.json`), p5k369/grawji

Official SDK (USB) — model headers:
- Scdouglas1999/NINA-Fujifilm-Native-Plugin — `Headers/GFX100SII.h`, `GFX100II.h`, `GFX100S.h`, `X-H2.h`; `CameraConfigs/GFX100SII.json`, `GFX100RF.json`
- Scdouglas1999/Fujicom — C# SDK wrapper + DLLs; also etra0/fujiset (Nim, enumerates XSDK API function codes), Kub1ga/fujifilm-sdk, lpauloin/Fujibooth, cofonseca/Fujimatic

Owner ruling 2026-09-02: GFX100RF is protocol-identical to GFX100S II (GFX100 II family, X-Processor 5) — vcam's `smoke-gfx100ii.py` profile applies directly.

## GFX100RF == GFX100S II, verified from the official SDK (2026-09-03)

Owner ruling checked against Scdouglas1999/NINA-Fujifilm-Native-Plugin@67acb50
(ships the official FUJIFILM X SDK per-model headers and configs):

| Comparison | Result |
|---|---|
| GFX100RF.json vs GFX100SII.json | identical except the ModelName string |
| GFX100SII.h vs GFX100II.h (API_PARAM) | 322 keys, 0 key diffs, 0 value diffs |
| GFX100SII.h vs GFX100S.h | 59 keys only in SII, 14 value diffs |
| GFX100SII.h vs GFX100.h | 60 keys only in SII, 18 value diffs |
| GFX100SII.h vs X-T5.h / X-H2.h | 4 / 10 keys only in SII, 7 value diffs each |
| RF+SII vs 100 II, only difference | DefaultMinExposure 1/16000 vs 1/32000 |

So the RF, the S II and the 100 II share one SDK capability table. This raises
vcam's GFX100 II profile from "a different body" to "the same capability
generation" - it still only proves agreement with vcam's author, not the
firmware, and it is USB SDK evidence, not proof the Wi-Fi surface matches.

## XApp's OWN native library — the authoritative source (found 2026-09-03)

`androidok/Frameport` carries `docs/reference/sources/xapp-native-ptpip.md`: a
Ghidra decompilation analysis of `libFTLPTPIP.so`, the native PTP/IP library
inside FUJIFILM XApp 2.7.5. This is Fujifilm's own implementation, so for an
XApp-era body it outranks every OSS reimplementation. 57 facts, confidence
tagged. The highest-value ones:

| Fact | Detail | Source ref |
|---|---|---|
| **0x100E InitiateCapture takes StorageID + ObjectFormatCode (2 params)** | `FTL_PTP_InitiateCapture`. hkr agrees (8-byte zero payload = 2 zero params). malc0mn/ptp-ip's single param is the outlier | libFTLPTPIP.so.c:3499-3563 |
| No 0xD208 write before the fire | absent from the whole capture path | — |
| **0x9022 is NOT in XApp's opcode set** | every 0x9022 citation in Frameport is sourced to fuji-cam-wifi-tool / libfuji, never to the XApp binary | master-constants.md:82 |
| Half-press = 0x9026 LockS1Lock, ONE uint32 AFArea param | real and used by XApp | libFTLPTPIP.so.c:7319-7357 |
| Half-release = 0x9027 UnlockS1Lock, five zero params | | libFTLPTPIP.so.c:7362-7397 |
| Movie 0x9020 = [StorageID, ObjectFormatCode], TransactionID saved; 0x9021 reads it back and zeros the slot | confirms the stop-needs-start-txid fix | libFTLPTPIP.so.c:7097-7219 |
| 0x1018 TerminateOpenCapture reads the 0x101C TransactionID | | libFTLPTPIP.so.c:6649,6782 |
| 55741/55742 open LAZILY, only from InitiateOpenCapture / Phase2; retry every 1 s | | libFTLPTPIP.so.c:9911-9944 |
| Init_Command_Ack status 0x2019 is RETRYABLE: 500 ms x 5 = 2.5 s. Fatal: 0x201D, 0x201E, 0x2000 | | libFTLPTPIP.so.c:9643-9706 |
| TransactionID counter wraps 0xFFFFFFFF -> 1 (skips -1) | | FTLPTP.so.c:1302-1371 |
| SessionID is hardcoded 1, never negotiated | | libFTLPTPIP.so.c:2540-2578 |
| Liveview framing: `secondaryLen` = LE u32 at byte offset 12; JPEG starts at `secondaryLen + 18` | ring buffer 2 x 200000 B | libFTLPTPIP.so.c:13114-13142 |
| 0x9022 response: 8-byte header, JPEG from offset 8 | hkr + Frameport agree | commands.cpp:425-437 |
| Function modes: IMAGE_RECEIVE=1, REMOTE=5, NEUTRAL20=6, FW_DATA_TRANSFER=19, IMAGE_VIEW_V2=20, IMAGE_LIVE_VIEW=22 | SetFunctionMode after OpenSession, BUSY 4102 retries 5 x 100 ms | ControlFFIR.java:113-119 |
| Version codes: Remote=0xDF24, RemotePhotoView=0xDF25, RemotePhotoViewEx=0xDF28, RemoteEx=0xDF2A, GPSSet=0xDF31 | GetFunctionVersion gates capability | ControlFFIR.java:51-59 |
| New opcodes: 0x9030 CancelInitiateCapture, 0x9060 SetCameraEvent (dataPhase=2, 6-byte payload), 0x9040/41/42 FmSendObjectInfo/Object/PartialObject (phone->camera), 0x9803-0x9805 vendor escape | 39 opcodes total in ExecPTPOperation | ANALYSIS.md:F09-F10 |
| Trap: the Java enum labels `PORT_THROUGH_SOCK` and `PORT_EVENT_SOCK` are SWAPPED vs native use | following the Java labels connects the wrong channels | — |

Also corrected here: the GFX100RF "undocumented wake UUID" (3B46EC2B /
0F36EC14) is the documented GPS "Location and Speed" characteristic, a 23-byte
write. Our 1-byte 0x01 is a truncated record that happens to work. And the RF
uses the RED-compliant camera-information service A9D2B304, not 117C4142 —
the SSID/passphrase live in service 4E941240, not in camera-info.
