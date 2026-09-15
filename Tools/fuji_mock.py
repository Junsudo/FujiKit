#!/usr/bin/env python3
"""
Fuji PTP-IP mock server for offline testing.

Speaks just enough of the Fuji PTP-IP protocol to verify that
FujiWirelessMac's wire encoding is correct:
  * 82-byte Fuji init handshake
  * 12-byte USB-style PTP containers (type=1 cmd, 2 data, 3 response)
  * Enough opcode responses that mode-switch, shutter, focus-area,
    MF-drive, and cameraaction round-trip without erroring.

Doesn't emulate a real camera — just replies with Response_OK (0x2001) so
we can see whether our packet layout matches what the wire expects, and
observe exactly which opcodes/parameters the app sends.

Usage:
    python3 fuji_mock.py

Then point FujiWirelessMac at 127.0.0.1:
    defaults write com.junsu.FujiWireless fuji.hostOverride 127.0.0.1
(and add support in the app to read that override)

The server prints every packet it receives with a decoded header so we
can eyeball what the app is doing on the wire.
"""
import os
import socket
import struct
import threading
import time
import sys
import json

# The harness redirects stdout to a file and kills the mock at the end; with
# block buffering the tail of the log (the STATE SUMMARY, the CloseSession
# verdict) was lost. Line-buffer so every line lands as it is printed.
sys.stdout.reconfigure(line_buffering=True)

# FUJI_MOCK_CMD_PORT lets Tools/ptpip_proxy_record.py sit on 55740 in front
# of the mock so a full fuji-mock-test session can be recorded to pcap.
CMD_PORT = int(os.environ.get("FUJI_MOCK_CMD_PORT", "55740"))
EVT_PORT = 55741
VID_PORT = 55742

INIT_ACK = bytes.fromhex(
    "44000000"                          # length = 68
    "02000000"                          # type = 2 (init reply)
    "00000000"                          # protocol
    "0870b0610a8b4593b2e79357dd36e050"  # GUID
    + "47004600580031003000300052004600"    # "GFX100RF"
    + "00" * 24                             # padding to hit 68 total
)
assert len(INIT_ACK) == 68, f"INIT_ACK size mismatch: {len(INIT_ACK)}"

def now():
    return time.strftime("%H:%M:%S")

def hexdump(b, n=48):
    return b[:n].hex() + ("…" if len(b) > n else "")

# --- opcode names ------------------------------------------------------------

OPCODES = {
    0x1001: "GetDeviceInfo",
    0x1002: "OpenSession",
    0x1003: "CloseSession",
    0x100E: "InitiateCapture",
    0x1014: "GetDevicePropDesc",
    0x1015: "GetDevicePropValue",
    0x1016: "SetDevicePropValue",
    0x1018: "TerminateOpenCapture",
    0x101B: "GetPartialObject",
    0x101C: "InitiateOpenCapture",
    0x9020: "InitiateMovieCapture",
    0x9021: "TerminateMovieCapture",
    0x9022: "GetCapturePreview",
    0x9026: "LockS1Lock",
    0x9027: "UnlockS1Lock",
    0x902B: "GetDeviceInfo_Fuji",
    0x9050: "GetImageImportFolders",
    0x9053: "GetImageImportDates",
    0x9054: "GetExtensionObjectInfo",
    0x9055: "GetExtensionThumb",
    # Test-only control opcodes (never sent to a real camera; the FujiPTP
    # library has no constant for them — only fuji-mock-test calls them).
    0x9FFE: "SetMockScenario",
    0x9FFF: "GetMockState",
}

# --- one-frame handler -------------------------------------------------------

def _check_bulb_sequence():
    """Verify bulb ops appear in libgphoto2 order:
    SHUTTER_BULB_SENTINEL → ACTION_S1_AF → InitiateCapture
    → ACTION_BULB_ON → InitiateCapture → ACTION_BULB_OFF → InitiateCapture
    """
    h = STATE["op_history"]
    # Find the sentinel — that's the start of a bulb sequence.
    for i, op in enumerate(h):
        if op == "SHUTTER_BULB_SENTINEL":
            tail = h[i:]
            required = ["ACTION_S1_AF", "InitiateCapture",
                        "ACTION_BULB_ON", "InitiateCapture",
                        "ACTION_BULB_OFF", "InitiateCapture"]
            # Verify each required op appears in the tail, in order.
            j = 0
            for op2 in tail:
                if j < len(required) and op2 == required[j]:
                    j += 1
            if j < len(required):
                STATE["gate_violations"].append(
                    f"bulb sequence: missing/out-of-order — got {tail[:12]}, expected {required} in order")
            return

def _print_state_summary():
    _check_bulb_sequence()
    print(f"[{now()}] === STATE SUMMARY ===")
    print(f"[{now()}] final DF00 (CameraState) = {STATE['df00']}")
    print(f"[{now()}] final DF01 (ClientState) = {STATE['df01']}")
    print(f"[{now()}] DF28 echo done: {STATE['df28_echoed']}")
    print(f"[{now()}] D226/D227 re-armed: {STATE['d226_zero']}/{STATE['d227_zero']}")
    print(f"[{now()}] capture txids in order: {STATE['capture_txids']}")
    print(f"[{now()}] total ops: {len(STATE['op_history'])}")
    if STATE["gate_violations"]:
        print(f"[{now()}] GATE VIOLATIONS ({len(STATE['gate_violations'])}):")
        for v in STATE["gate_violations"]:
            print(f"[{now()}]   ✗ {v}")
    else:
        print(f"[{now()}] all sequence gates PASSED")

STATE = {
    "df00": 0,          # camera state
    "df01": 0,          # client state
    "df28_echoed": False,
    "d226_zero": False,
    "d227_zero": False,
    "op_history": [],   # opcode sequence
    "gate_violations": [],
    "capture_txids": [],  # for shutter hold+drain matching
    # Shutter scenarios (set via 0x9FFE param0):
    #   0 default  — 0x100E answered 0x2001 immediately
    #   1 capture-rc — 0x100E answered 0x2019 DeviceBusy; a following 0x9022 is a gate violation
    #   2 hold     — 0x100E response withheld until 0x9022 arrives (X-T1 held-response hypothesis)
    #   3 preview-rc — 0x9022 answered 0x2019 with no data phase
    "scenario": 0,
    "held_capture": None,       # txid of a withheld 0x100E response (scenario 2)
    "capture_failed": False,    # scenario 1: last 0x100E was refused
    "capture_response_sent": True,
    #   4 emit-events — after the 0x100E OK, push 0xC004/0xC001/0x400D on 55741
    "event_sock": None,          # connected 55741 client, if any
    "capture_resp_at": None,     # monotonic time the last 0x100E OK went out
    "preview_delay_ms": None,    # 0x9022 arrival minus capture_resp_at
    #   5 af-ok   — D209 AFStatus answers 1, 1, then 0 (focus acquired)
    #   6 af-fail — D209 AFStatus answers 3 (focus failed)
    "d208": 0,                   # last D208 value written; echoed on read-back
    # Object transfer (CP-T1). 0x1008 answers a PTP ObjectInfo whose
    # compressed_size is object_size; 0x101B serves deterministic bytes in
    # up-to-1 MiB chunks. Scenarios:
    #   9  hang        — chunk index >= 3 is never answered (socket stays open, mock keeps reading)
    #   10 peer-close  — after chunk index 3 the mock closes the command socket (no goodbye)
    #   11 small-object— plain 3 MiB object
    #   12 late-data-only — 0x9050 is not answered; the NEXT command is preceded by a DATA
    #                    container for the old txid and no RESPONSE ever comes
    #   13 slow-chunks — 30 MiB object, 300 ms before every chunk
    #   15 halfpress   — 0x9026/0x9027 answer OK; every lock queues D209 = 1, 1, 2 (HP-01)
    "object_size": 3 * 1024 * 1024,
    "hang_at_chunk": None,
    "peer_close_at_chunk": None,
    "chunk_delay": 0.0,
    "late_data_pending": None,   # (txid, code) whose DATA is emitted before the next command
    "late_data_ops": set(),      # opcodes withheld under scenario 12
    "close_socket": False,
    # Open-capture tracking (LV-01): one 0x101C may be live at a time; the
    # bootstrap must close its own with 0x1018 before DF01=20, and the
    # gallery probe 0x9054 must never run while a capture is open.
    "open_capture_txid": None,
    # Scripted D212 event lists, popped one per GetProp(0xD212). The first
    # poll must carry DF00=6 so waitForAccess() completes against the mock.
    "d212_queue": [[(0xDF00, 6)]],
    "d209_queue": [],            # scripted D209 answers, default value when empty
}

def _object_info(handle):
    """Minimal PTP ObjectInfo: StorageID, ObjectFormat 0x3801 (EXIF/JPEG),
    ProtectionStatus, ObjectCompressedSize, ThumbFormat/Size/Width/Height,
    ImageWidth/Height/BitDepth, Parent, Association, SeqNo, then a filename
    PTP string. compressed_size sits at offset 8 as the app expects."""
    body = struct.pack("<IHHIHIIIIIIIHII", 0x10000001, 0x3801, 0, STATE["object_size"],
                       0x3808, 16420, 640, 480, 11648, 8736, 24, 0, 0, 0, handle)
    name = f"DSCF{handle:04d}.JPG"
    body += struct.pack("<B", len(name) + 1) + name.encode("utf-16le") + b"\x00\x00"
    body += b"\x00" * 3  # empty capture/modification date strings + keywords
    return body

def _object_chunk(offset, size):
    total = STATE["object_size"]
    n = max(0, min(size, total - offset))
    # deterministic pattern so the client can verify bytes if it wants
    return bytes(((offset + i) * 7 + 3) & 0xFF for i in range(n))

def _push_event(code, p1=0, p2=0, txid=0):
    """Fuji event container on 55741 (malc0mn FujiEventPacket): u32 len |
    u16 DataPhase=4 | u16 EventCode | u32 Amount=1 | u32 TxID | u32 P1..P3."""
    sock = STATE["event_sock"]
    if sock is None:
        print(f"[{now()}] evt:   (no event client — 0x{code:04X} not sent)")
        return
    body = struct.pack("<HHIIIII", 4, code, 1, txid, p1, p2, 0)
    try:
        sock.sendall(struct.pack("<I", 4 + len(body)) + body)
        print(f"[{now()}] evt:   → event 0x{code:04X} p1={p1} p2={p2}")
    except OSError as e:
        print(f"[{now()}] evt:   send failed: {e}")

def _record_op(name):
    STATE["op_history"].append(name)

def _check_gallery_reentry_ritual():
    """Called when the client sends 0x9054 with a sentinel handle. Verifies
    the prior operations match libfuji's fuji_config_image_gallery order.
    """
    h = STATE["op_history"]
    # Look for the last DF01=20 write.
    last_df01_20 = None
    for i, op in enumerate(h):
        if op == "SET_DF01=20":
            last_df01_20 = i
    if last_df01_20 is None:
        return  # first-connect gallery, no ritual needed
    prior = h[:last_df01_20]
    if "SET_DF00=6" not in prior:
        STATE["gate_violations"].append("gallery re-entry: DF00=6 must be set BEFORE DF01=20")
    if "DF28_ECHO" not in h[last_df01_20:]:
        STATE["gate_violations"].append("gallery re-entry: DF28 get-then-echo missing after DF01=20")
    if "SET_D226=0" not in h[last_df01_20:] or "SET_D227=0" not in h[last_df01_20:]:
        STATE["gate_violations"].append("gallery re-entry: D226/D227 re-arm missing")


def handle_cmd(sock):
    """One TCP connection = one PTP-IP command session."""
    # Read the 82-byte Fuji init packet.
    init = b""
    while len(init) < 82:
        chunk = sock.recv(82 - len(init))
        if not chunk:
            print(f"[{now()}] cmd: client disconnected during init"); return
        init += chunk
    guid = init[16:32].hex()
    proto = struct.unpack("<I", init[8:12])[0]
    print(f"[{now()}] cmd: init packet {len(init)} B, guid={guid}, proto=0x{proto:08x}")
    sock.sendall(INIT_ACK)
    print(f"[{now()}] cmd: sent 68-byte init ACK")

    # Now stream USB-style containers.
    while True:
        header = _recv_exact(sock, 4)
        if header is None:
            print(f"[{now()}] cmd: client closed after ACK"); return
        length = struct.unpack("<I", header)[0]
        if length == 8:
            rest = _recv_exact(sock, 4)
            if rest and rest.hex() == "ffffffff":
                print(f"[{now()}] cmd: goodbye packet received")
                _print_state_summary()
                return
        rest = _recv_exact(sock, length - 4)
        if rest is None:
            print(f"[{now()}] cmd: short read on body"); return
        typ, code = struct.unpack("<HH", rest[:4])
        txid = struct.unpack("<I", rest[4:8])[0]
        params_bytes = rest[8:]
        params = list(struct.unpack("<" + "I" * (len(params_bytes) // 4),
                                    params_bytes[: (len(params_bytes) // 4) * 4]))
        name = OPCODES.get(code, f"0x{code:04X}")
        typ_name = {1: "cmd", 2: "data", 3: "resp", 4: "event"}.get(typ, f"?{typ}")
        print(f"[{now()}] cmd: recv {typ_name} {name} tx={txid} params={params} bytes={hexdump(rest)}")

        if typ == 1:  # command
            late = STATE["late_data_pending"]
            if late is not None and late[0] != txid:
                # Scenario 12: the withheld answer arrives late as DATA only —
                # exactly what the GFX100RF did for 0x9054 on 2026-09-10.
                _send_container(sock, 2, late[1], late[0], data=b"\x01\x00\x00\x00")
                STATE["late_data_pending"] = None
                _record_op(f"LATE_DATA_ONLY(tx={late[0]})")
                print(f"[{now()}] cmd:   → late DATA-only container for tx={late[0]} (no response will follow)")
            _reply_to(sock, code, txid, params, sock_hint=sock)
            if STATE["close_socket"]:
                STATE["close_socket"] = False
                print(f"[{now()}] cmd: scenario peer-close — closing the command socket mid-transfer")
                _print_state_summary()
                try:
                    sock.shutdown(socket.SHUT_RDWR)
                except OSError:
                    pass
                sock.close()   # explicit: the thread's args keep the object alive otherwise
                return

def _recv_exact(sock, n):
    buf = b""
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            return None
        buf += chunk
    return buf

def _send_container(sock, typ, code, txid, params=b"", data=b""):
    body = struct.pack("<HH", typ, code) + struct.pack("<I", txid) + params + data
    pkt = struct.pack("<I", len(body) + 4) + body
    sock.sendall(pkt)

def _reply_to(sock, code, txid, params, sock_hint=None):
    """Reply appropriately for each opcode we care about."""
    if code == 0x1015:  # GetDevicePropValue
        prop = params[0]
        _record_op(f"GET_0x{prop:04X}")
        if prop == 0xDF28:
            STATE["df28_echoed"] = False  # will flip true when set-back arrives
        if prop == 0xD212:
            events = STATE["d212_queue"].pop(0) if STATE["d212_queue"] else []
            payload = struct.pack("<H", len(events)) + b"".join(struct.pack("<HI", c, v) for c, v in events)
        elif prop == 0xD620 and STATE.get("d620") is not None:
            payload = struct.pack("<I", STATE["d620"])
        elif prop == 0xD208:
            payload = struct.pack("<H", STATE["d208"] & 0xFFFF)
        elif prop == 0xD209 and STATE["d209_queue"]:
            payload = struct.pack("<H", STATE["d209_queue"].pop(0))
        elif prop in STATE.get("props_set", {}):
            # 0xD17C AF frame: the value the client wrote reads back (u32)
            payload = struct.pack("<I", STATE["props_set"][prop] & 0xFFFFFFFF)
        else:
            payload = _mock_prop_value(prop)
        _send_container(sock, 2, code, txid, data=payload)
        _send_container(sock, 3, 0x2001, txid)
        print(f"[{now()}] cmd:   → data {len(payload)} B + response OK")
    elif code == 0x1014:  # GetDevicePropDesc
        prop = params[0]
        _record_op(f"DESC_0x{prop:04X}")
        desc = _mock_prop_desc(prop)
        _send_container(sock, 2, code, txid, data=desc)
        _send_container(sock, 3, 0x2001, txid)
        print(f"[{now()}] cmd:   → desc {len(desc)} B + response OK")
    elif code == 0x1016:  # SetDevicePropValue - expect a data phase next
        prop = params[0]
        print(f"[{now()}] cmd:   set — waiting for data container")
        _wait_and_ack_data_then_response_tracked(sock, code, txid, prop)
    elif code == 0x902B:  # Fuji GetDeviceInfo
        _record_op("GetDeviceInfo_Fuji")
        payload = b"\x00" * 128  # mock
        _send_container(sock, 2, code, txid, data=payload)
        _send_container(sock, 3, 0x2001, txid)
        print(f"[{now()}] cmd:   → mock DeviceInfo {len(payload)} B + OK")
    elif code in STATE["late_data_ops"]:
        _record_op(f"WITHHELD_0x{code:04X}")
        STATE["late_data_pending"] = None if STATE.get("never_answer") else (txid, code)
        print(f"[{now()}] cmd:   → withholding the answer to 0x{code:04X} tx={txid} (scenario 12)")
    elif code == 0x1008:  # GetObjectInfo
        handle = params[0] if params else 0
        _record_op(f"GetObjectInfo(0x{handle:08X})")
        payload = _object_info(handle)
        _send_container(sock, 2, code, txid, data=payload)
        _send_container(sock, 3, 0x2001, txid)
        print(f"[{now()}] cmd:   → ObjectInfo {len(payload)} B (size {STATE['object_size']}) + OK")
    elif code == 0x101B:  # GetPartialObject(handle, offset, size)
        handle, offset, size = (params + [0, 0, 0])[:3]
        index = offset // (1024 * 1024)
        _record_op(f"GetPartialObject(0x{offset:X})")
        if STATE["hang_at_chunk"] is not None and index >= STATE["hang_at_chunk"]:
            _record_op("HANG_AT_CHUNK")
            print(f"[{now()}] cmd:   → chunk {index} NOT answered (scenario hang) — socket stays open")
            return
        if STATE["chunk_delay"]:
            time.sleep(STATE["chunk_delay"])
        payload = _object_chunk(offset, size)
        _send_container(sock, 2, code, txid, data=payload)
        _send_container(sock, 3, 0x2001, txid, params=struct.pack("<I", len(payload)))
        print(f"[{now()}] cmd:   → chunk {index} {len(payload)} B + OK")
        if STATE["peer_close_at_chunk"] is not None and index >= STATE["peer_close_at_chunk"]:
            STATE["close_socket"] = True
    elif code == 0x1003:  # CloseSession — PTP defines NO parameters
        _record_op("CloseSession")
        if params:
            STATE["gate_violations"].append(f"CloseSession sent with parameters {params} (camera answers 0x2006)")
            _send_container(sock, 3, 0x2006, txid)
            print(f"[{now()}] cmd:   → CloseSession REFUSED 0x2006 (parameters present)")
        else:
            _send_container(sock, 3, 0x2001, txid)
            print(f"[{now()}] cmd:   → CloseSession OK")
    elif code == 0x9FFE:  # SetMockScenario — test-only
        sc = params[0] if params else 0
        STATE["scenario"] = sc
        STATE["held_capture"] = None
        STATE["capture_failed"] = False
        STATE["capture_response_sent"] = True
        STATE["d209_queue"] = {5: [1, 1, 0], 6: [3]}.get(sc, [])
        # 7 empty-card: next D212 poll reports D222=0 and D620 reads 0
        # 8 card-56:    next D212 poll reports D222=56 and D620 reads 56
        STATE["d212_queue"] = {7: [[(0xD222, 0)]], 8: [[(0xD222, 56)]]}.get(sc, [])
        STATE["d620"] = {7: 0, 8: 56}.get(sc)
        # hang / peer-close need more than 3 chunks so "chunk 3" exists
        STATE["object_size"] = {13: 30 * 1024 * 1024, 9: 8 * 1024 * 1024, 10: 8 * 1024 * 1024}.get(sc, 3 * 1024 * 1024)
        STATE["hang_at_chunk"] = 3 if sc == 9 else None
        STATE["peer_close_at_chunk"] = 3 if sc == 10 else None
        STATE["chunk_delay"] = 0.3 if sc == 13 else 0.0
        STATE["late_data_pending"] = None
        STATE["late_data_ops"] = {0x9050} if sc in (12, 14) else set()
        STATE["never_answer"] = (sc == 14)     # 14: withhold 0x9050 forever, no late data
        _record_op(f"SCENARIO={sc}")
        _send_container(sock, 3, 0x2001, txid)
        print(f"[{now()}] cmd:   → scenario {sc} set + OK")
    elif code == 0x101C:  # InitiateOpenCapture — one live capture at a time
        _record_op("InitiateOpenCapture")
        if STATE["open_capture_txid"] is not None:
            STATE["gate_violations"].append(
                f"open-capture: nested 0x101C tx={txid} while tx={STATE['open_capture_txid']} is still open")
        STATE["open_capture_txid"] = txid
        _send_container(sock, 3, 0x2001, txid)
        print(f"[{now()}] cmd:   → InitiateOpenCapture OK (open tx={txid})")
    elif code == 0x1018:  # TerminateOpenCapture — must name the open txid
        _record_op("TerminateOpenCapture")
        want = STATE["open_capture_txid"]
        got = params[0] if params else None
        if want is None:
            STATE["gate_violations"].append(f"open-capture: 0x1018({got}) with no open capture")
        elif got != want:
            STATE["gate_violations"].append(f"open-capture: 0x1018({got}) does not match open tx={want}")
        STATE["open_capture_txid"] = None
        _send_container(sock, 3, 0x2001, txid)
        print(f"[{now()}] cmd:   → TerminateOpenCapture OK (closed tx={got})")
    elif code == 0x100E:  # InitiateCapture — no data phase
        _record_op("InitiateCapture")
        STATE["capture_txids"].append(txid)
        sc = STATE["scenario"]
        if sc == 1:
            STATE["capture_failed"] = True
            STATE["capture_response_sent"] = True
            _send_container(sock, 3, 0x2019, txid)
            print(f"[{now()}] cmd:   → InitiateCapture REFUSED 0x2019 (scenario 1)")
        elif sc == 2:
            STATE["held_capture"] = txid
            STATE["capture_response_sent"] = False
            print(f"[{now()}] cmd:   → InitiateCapture response WITHHELD until 0x9022 (scenario 2)")
        else:
            STATE["capture_response_sent"] = True
            _send_container(sock, 3, 0x2001, txid)
            STATE["capture_resp_at"] = time.monotonic()
            print(f"[{now()}] cmd:   → InitiateCapture OK")
            if sc == 4:
                _push_event(0xC004, p1=0x00000042, txid=txid)      # ObjectAdded
                _push_event(0xC001, p2=104, txid=txid)             # PreviewAvailable
                _push_event(0x400D, txid=txid)                     # CaptureComplete
    elif code == 0x9054:  # GetExtensionObjectInfo — gallery re-entry probe
        _record_op(f"GetExtObjInfo(0x{params[0]:08X})")
        if STATE["open_capture_txid"] is not None:
            STATE["gate_violations"].append(
                f"gallery: 0x9054 sent while open capture tx={STATE['open_capture_txid']} is still live")
        if params and params[0] == 0x10000001:
            _check_gallery_reentry_ritual()
        _send_container(sock, 2, code, txid, data=b"\x00" * 142)
        _send_container(sock, 3, 0x2001, txid)
        print(f"[{now()}] cmd:   → gallery info stub 142 B + OK")
    elif code == 0x9FFF:  # GetMockState — test-only: gate verdict as JSON
        _check_bulb_sequence()
        payload = json.dumps({
            "op_history": STATE["op_history"],
            "gate_violations": STATE["gate_violations"],
            "capture_txids": STATE["capture_txids"],
            "preview_delay_ms": STATE["preview_delay_ms"],
        }).encode("utf-8")
        _send_container(sock, 2, code, txid, data=payload)
        _send_container(sock, 3, 0x2001, txid)
        print(f"[{now()}] cmd:   → mock state {len(payload)} B ({len(STATE['gate_violations'])} violations) + OK")
    elif code == 0x9055:  # GetExtensionThumb — sentinel probe answers the newest thumb
        _record_op(f"GetExtThumb(0x{params[0]:08X})" if params else "GetExtThumb")
        if STATE["open_capture_txid"] is not None:
            STATE["gate_violations"].append(
                f"gallery: 0x9055 sent while open capture tx={STATE['open_capture_txid']} is still live")
        if params and params[0] == 0x10000001:
            _check_gallery_reentry_ritual()
        payload = b"\xff\xd8" + b"\x00" * 100 + b"\xff\xd9"
        _send_container(sock, 2, code, txid, data=payload)
        _send_container(sock, 3, 0x2001, txid)
        print(f"[{now()}] cmd:   → sentinel thumb {len(payload)} B + OK")
    elif code == 0x9022:  # GetCapturePreview
        _record_op("GetCapturePreview")
        sc = STATE["scenario"]
        if STATE["capture_resp_at"] is not None:
            STATE["preview_delay_ms"] = int((time.monotonic() - STATE["capture_resp_at"]) * 1000)
            print(f"[{now()}] cmd:   (0x9022 arrived {STATE['preview_delay_ms']} ms after the 0x100E response)")
        if STATE["capture_failed"]:
            STATE["gate_violations"].append(
                "capture: 0x9022 sent after 0x100E was refused (client did not honour the response code)")
        if sc != 2 and not STATE["capture_response_sent"]:
            STATE["gate_violations"].append("capture: 0x9022 arrived before the 0x100E response was sent")
        held = STATE["held_capture"]
        if held is not None:
            _send_container(sock, 3, 0x2001, held)
            STATE["held_capture"] = None
            STATE["capture_response_sent"] = True
            _record_op("HELD_CAPTURE_RELEASED")
            print(f"[{now()}] cmd:   → released withheld InitiateCapture OK tx={held}")
        if sc == 3:
            _send_container(sock, 3, 0x2019, txid)
            print(f"[{now()}] cmd:   → preview REFUSED 0x2019 (scenario 3)")
        else:
            payload = b"\xff\xd8" + b"\x00" * 100 + b"\xff\xd9"
            _send_container(sock, 2, code, txid, data=payload)
            _send_container(sock, 3, 0x2001, txid)
            print(f"[{now()}] cmd:   → fake preview {len(payload)} B + OK")
    elif code == 0x9026:  # LockS1Lock(afArea) — Wi-Fi half-press (HP-01)
        _record_op(f"LockS1Lock({params[0] if params else 0})")
        if STATE["scenario"] == 15:
            STATE["d209_queue"] = [1, 1, 2]   # searching, searching, locked
        _send_container(sock, 3, 0x2001, txid)
        print(f"[{now()}] cmd:   → LockS1Lock OK")
    elif code == 0x9027:  # UnlockS1Lock
        _record_op("UnlockS1Lock")
        _send_container(sock, 3, 0x2001, txid)
        print(f"[{now()}] cmd:   → UnlockS1Lock OK")
    else:
        _send_container(sock, 3, 0x2001, txid)
        print(f"[{now()}] cmd:   → OK (default)")

def _wait_and_ack_data_then_response(sock, code, txid):
    _wait_and_ack_data_then_response_tracked(sock, code, txid, prop=None)

def _wait_and_ack_data_then_response_tracked(sock, code, txid, prop):
    header = _recv_exact(sock, 4)
    length = struct.unpack("<I", header)[0]
    rest = _recv_exact(sock, length - 4)
    typ, dcode = struct.unpack("<HH", rest[:4])
    dtxid = struct.unpack("<I", rest[4:8])[0]
    payload = rest[8:]
    print(f"[{now()}] cmd:   set data phase tx={dtxid} payload={hexdump(payload)}")
    if prop is not None and len(payload) >= 2:
        v = struct.unpack("<H", payload[:2])[0]
        if prop == 0xD17C and len(payload) >= 4:
            # AF frame is a u32: record and echo the whole value
            v = struct.unpack("<I", payload[:4])[0]
            STATE.setdefault("props_set", {})[prop] = v
        _record_op(f"SET_0x{prop:04X}={v}")
        if prop == 0xDF00:
            STATE["df00"] = v
            _record_op(f"SET_DF00={v}")
        elif prop == 0xDF01:
            STATE["df01"] = v
            _record_op(f"SET_DF01={v}")
            if v == 20 and STATE["open_capture_txid"] is not None:
                STATE["gate_violations"].append(
                    f"bootstrap: DF01=20 written while open capture tx={STATE['open_capture_txid']} is still live")
        elif prop == 0xDF28:
            STATE["df28_echoed"] = True
            _record_op("DF28_ECHO")
        elif prop == 0xD226 and v == 0:
            STATE["d226_zero"] = True
            _record_op("SET_D226=0")
        elif prop == 0xD227 and v == 0:
            STATE["d227_zero"] = True
            _record_op("SET_D227=0")
        elif prop == 0xD208:
            STATE["d208"] = v
            names = {0x0304: "SHOOT", 0x0200: "S1_AF", 0x0004: "CANCEL_S1",
                     0x0500: "BULB_ON", 0x000C: "BULB_OFF",
                     0xA000: "MF_START", 0x0006: "MF_STOP",
                     0x9300: "AFC_START", 0x0005: "AFC_STOP"}
            _record_op(f"ACTION_{names.get(v, hex(v))}")
        elif prop == 0x500D and len(payload) >= 4:
            u32 = struct.unpack("<I", payload[:4])[0]
            if u32 == 0xFFFFFFFF:
                _record_op("SHUTTER_BULB_SENTINEL")
    _send_container(sock, 3, 0x2001, txid)
    print(f"[{now()}] cmd:   → set OK")

# --- mock prop values --------------------------------------------------------

MOCK_VALUES = {
    0xD001: (4, 11),         # FilmSim Classic Chrome
    0x5005: (4, 32781),      # WB (a Fuji Fluorescent value)
    0xD023: (0, 0),          # Grain — empty (matches real camera)
    0xD029: (0, 0),          # Shadow — empty
    0xD01C: (0, 0),          # NR — empty
    0xD018: (4, 1),          # Quality RAW+NORMAL
    0xD02A: (6, 0x80003200), # ISO AUTO 12800
    0x5007: (4, 400),        # F4.0
    0x500D: (6, 7812),       # Shutter ≈1/128s
    0x5010: (3, 0),          # EV 0
    0x500A: (4, 32769),      # Focus AF-S
    0xD017: (0, 0),          # Kelvin (empty since WB isn't Kelvin)
    0xD026: (4, 3),          # MFAssist Peak-White L
    0xD01B: (4, 100),        # LV zoom 100%
    0xD171: (3, 0),          # MF position
    0xD242: (2, 3),          # Battery 3 bars
    0xD229: (6, 1889),       # 1889 shots remaining
    0xD22A: (6, 6609),       # 110 minutes video
    0xD209: (4, 2),          # AFStatus OK
    0xD216: (0, 0),          # accelerometer stub
    0xD007: (4, 200),        # DR200
    0xD02E: (4, 0),          # DR Priority Off
    0xD241: (4, 0x0A),       # Aspect 3:2
    0xD020: (4, 1),          # Face detection Off
    0xD322: (4, 1),          # Long NR Off
    0xD213: (4, 0),          # AE lock Off
    0xD025: (4, 3),          # 117-point grid
    0xD17C: (6, 0x04030806), # AF frame: top byte 4, grid 3 (13×9), col 8, row 6 (as seen on the GFX100RF)
    0xD323: (4, 0),          # DMF Off
    0xD35F: (4, 1),          # Meters
    0xD207: (4, 1),          # AF priority
    0xDF01: (4, 20),         # ClientState XApp gallery
    0xDF00: (4, 6),          # CameraState REMOTE_ACCESS
    0xDF2A: (6, 2),          # RemoteExVersion 02000000 — the real GFX100RF value; the entry must write it back
    0xDF28: (6, 3),
    0xD226: (4, 0),
    0xD227: (4, 0),
    0xD244: (6, 0x00010001),
}

def _mock_prop_value(prop):
    entry = MOCK_VALUES.get(prop, (4, 0))
    dt, val = entry
    if dt == 0:
        return b""
    if dt == 2:
        return struct.pack("<B", val & 0xFF)
    if dt == 3:
        return struct.pack("<h", val & 0xFFFF)
    if dt == 4:
        return struct.pack("<H", val & 0xFFFF)
    if dt == 6:
        return struct.pack("<I", val & 0xFFFFFFFF)
    return b""

def _mock_prop_desc(prop):
    """Descriptor: code, dt, getset, factory, current, formFlag, form data."""
    entry = MOCK_VALUES.get(prop, (4, 0))
    dt, val = entry
    if dt == 0:
        return b""
    header = struct.pack("<HHB", prop, 4, 1)  # dt=UINT16 default
    v = struct.pack("<H", val & 0xFFFF)
    body = v + v  # factory + current
    return header + body + b"\x00"  # formFlag=0 no form

# --- aux sockets -------------------------------------------------------------

def handle_aux(sock, name):
    print(f"[{now()}] {name}: client connected")
    try:
        # Just keep the socket alive; write a fake JPEG once every ~200ms if video
        if name == "video":
            fake = b"\xff\xd8" + (b"\x00" * 300) + b"\xff\xd9"
            body_hdr = b"\x00" * 14
            packet = struct.pack("<I", 4 + len(body_hdr) + len(fake)) + body_hdr + fake
            while True:
                sock.sendall(packet)
                time.sleep(0.03)  # 30 fps
        else:
            STATE["event_sock"] = sock
            while sock.recv(4096):
                pass
    except OSError as e:
        print(f"[{now()}] {name}: {e}")

def serve(port, handler, label):
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("127.0.0.1", port))
    s.listen(1)
    print(f"[{now()}] {label}: listening on 127.0.0.1:{port}")
    while True:
        conn, _ = s.accept()
        threading.Thread(target=handler, args=(conn,), daemon=True).start()

if __name__ == "__main__":
    threading.Thread(target=serve, args=(EVT_PORT, lambda s: handle_aux(s, "event"), "event"), daemon=True).start()
    threading.Thread(target=serve, args=(VID_PORT, lambda s: handle_aux(s, "video"), "video"), daemon=True).start()
    serve(CMD_PORT, handle_cmd, "cmd")
