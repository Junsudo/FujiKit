#!/usr/bin/env python3
"""Decode a packet capture of Fuji PTP/IP traffic into a readable timeline.

    Tools/ptpip_decode.py capture.pcap            # text timeline
    Tools/ptpip_decode.py capture.pcap --json out.json
    Tools/ptpip_decode.py capture.pcap --writes   # only property writes, one per line

Reads pcap (µs/ns, either byte order) and pcapng. Link layers: Ethernet,
BSD loopback/NULL, raw IPv4, and Apple PKTAP (what tcpdump writes on an
rvi0 interface from `rvictl`). Reassembles each TCP direction, then parses
the Fuji flavour of PTP/IP: the 82-byte init packet and its 68-byte reply,
then USB-style 12-byte containers (cmd/data/resp/event) with no PTP/IP
packet-type wrapper, and the 8-byte `08 00 00 00 ff ff ff ff` goodbye.

Standard library only. Names come from Tools/fuji_mock.py's opcode list
(copied here) and from Sources/FujiPTP/FujiPropertyNames.swift +
FujiSDKPropertyNames.swift when the script runs inside the repo.
"""
import json
import os
import re
import struct
import sys
from collections import defaultdict

PTP_PORTS = {55740: "cmd", 55741: "event", 55742: "video"}

OPCODES = {
    0x1001: "GetDeviceInfo", 0x1002: "OpenSession", 0x1003: "CloseSession",
    0x1004: "GetStorageIDs", 0x1005: "GetStorageInfo", 0x1006: "GetNumObjects",
    0x1007: "GetObjectHandles", 0x1008: "GetObjectInfo", 0x1009: "GetObject",
    0x100A: "GetThumb", 0x100B: "DeleteObject", 0x100E: "InitiateCapture",
    0x1014: "GetDevicePropDesc", 0x1015: "GetDevicePropValue",
    0x1016: "SetDevicePropValue", 0x1017: "ResetDevicePropValue",
    0x1018: "TerminateOpenCapture", 0x101B: "GetPartialObject",
    0x101C: "InitiateOpenCapture",
    0x9020: "InitiateMovieCapture", 0x9021: "TerminateMovieCapture",
    0x9022: "GetCapturePreview", 0x9026: "SetFocusPoint", 0x9027: "ResetFocusPoint",
    0x902B: "GetDeviceInfo_Fuji", 0x902C: "StepShutterSpeed", 0x902D: "StepFNumber",
    0x902E: "StepExposureBias", 0x9050: "GetImageImportFolders",
    0x9053: "GetImageImportDates", 0x9054: "GetExtensionObjectInfo",
    0x9055: "GetExtensionThumb",
}
RESPONSES = {
    0x2001: "OK", 0x2002: "GeneralError", 0x2003: "SessionNotOpen",
    0x2005: "OperationNotSupported", 0x2006: "ParameterNotSupported",
    0x2007: "IncompleteTransfer", 0x2009: "InvalidObjectHandle",
    0x200A: "DevicePropNotSupported", 0x200B: "InvalidObjectFormatCode",
    0x2013: "StoreNotAvailable", 0x2019: "DeviceBusy", 0x201B: "InvalidParameter",
    0x201C: "InvalidDevicePropFormat", 0x201D: "InvalidDevicePropValue",
    0x201E: "InvalidParameter2", 0x2020: "InvalidTransactionID",
}
EVENTS = {
    0x4002: "ObjectAdded", 0x4004: "StoreAdded", 0x4006: "DevicePropChanged",
    0x4008: "DeviceInfoChanged", 0x400C: "StorageInfoChanged", 0x400D: "CaptureComplete",
    0xC001: "Fuji.PreviewAvailable", 0xC004: "Fuji.ObjectAdded",
}
DATATYPES = {1: "INT8", 2: "UINT8", 3: "INT16", 4: "UINT16", 5: "INT32", 6: "UINT32",
             7: "INT64", 8: "UINT64", 0xFFFF: "STR"}
TYPES = {1: "cmd", 2: "data", 3: "resp", 4: "event"}


def load_prop_names():
    names = {}
    here = os.path.dirname(os.path.abspath(__file__))
    for fn in ("FujiPropertyNames.swift", "FujiSDKPropertyNames.swift"):
        p = os.path.join(here, "..", "Sources", "FujiPTP", fn)
        try:
            with open(p, encoding="utf-8") as f:
                for m in re.finditer(r'0x([0-9A-Fa-f]{4})\s*:\s*"([^"]+)"', f.read()):
                    names.setdefault(int(m.group(1), 16), m.group(2))
        except OSError:
            pass
    return names


PROP_NAMES = load_prop_names()


def prop_name(code):
    n = PROP_NAMES.get(code)
    return f"0x{code:04X}{' ' + n if n else ''}"


# --- capture file readers -------------------------------------------------

def read_capture(path):
    """Yield (timestamp_seconds, linktype, frame_bytes)."""
    with open(path, "rb") as f:
        blob = f.read()
    if len(blob) < 4:
        return
    magic = blob[:4]
    if magic == b"\x0a\x0d\x0d\x0a":
        yield from _read_pcapng(blob)
    else:
        yield from _read_pcap(blob)


def _read_pcap(blob):
    magic = struct.unpack("<I", blob[:4])[0]
    if magic in (0xA1B2C3D4, 0xA1B23C4D):
        end = "<"
    elif magic in (0xD4C3B2A1, 0x4D3CB2A1):
        end = ">"
    else:
        raise SystemExit(f"not a pcap/pcapng file (magic {blob[:4].hex()})")
    nanos = magic in (0xA1B23C4D, 0x4D3CB2A1)
    _, _, _, _, _, link = struct.unpack(end + "HHiIII", blob[4:24])
    off = 24
    while off + 16 <= len(blob):
        sec, frac, incl, _orig = struct.unpack(end + "IIII", blob[off:off + 16])
        off += 16
        frame = blob[off:off + incl]
        off += incl
        yield sec + frac / (1e9 if nanos else 1e6), link, frame


def _read_pcapng(blob):
    off = 0
    end = "<"
    links = []
    tsres = []
    while off + 12 <= len(blob):
        btype = struct.unpack(end + "I", blob[off:off + 4])[0]
        if btype == 0x0A0D0D0A:
            bom = blob[off + 8:off + 12]
            end = "<" if bom == b"\x4d\x3c\x2b\x1a" else ">"
            links, tsres = [], []
            btype = struct.unpack(end + "I", blob[off:off + 4])[0]
        blen = struct.unpack(end + "I", blob[off + 4:off + 8])[0]
        if blen < 12:
            break
        body = blob[off + 8:off + blen - 4]
        if btype == 1:  # IDB
            link = struct.unpack(end + "H", body[:2])[0]
            res = 1e6
            o = 8
            while o + 4 <= len(body):
                code, ln = struct.unpack(end + "HH", body[o:o + 4])
                val = body[o + 4:o + 4 + ln]
                if code == 9 and ln == 1:  # if_tsresol
                    v = val[0]
                    res = (2 ** (v & 0x7F)) if v & 0x80 else 10 ** (v & 0x7F)
                if code == 0:
                    break
                o += 4 + ((ln + 3) & ~3)
            links.append(link)
            tsres.append(res)
        elif btype == 6:  # EPB
            iface, th, tl, cap, _orig = struct.unpack(end + "IIIII", body[:20])
            frame = body[20:20 + cap]
            ts = ((th << 32) | tl) / (tsres[iface] if iface < len(tsres) else 1e6)
            yield ts, (links[iface] if iface < len(links) else 1), frame
        elif btype == 3:  # simple packet block
            _orig = struct.unpack(end + "I", body[:4])[0]
            yield 0.0, (links[0] if links else 1), body[4:]
        off += blen


# --- link / network / transport -------------------------------------------

def ip_payload(link, frame):
    """Return the IPv4 packet bytes inside a frame, or None."""
    if link == 1:  # EN10MB
        if len(frame) < 14:
            return None
        et = struct.unpack("!H", frame[12:14])[0]
        o = 14
        while et == 0x8100 and len(frame) >= o + 4:  # VLAN
            et = struct.unpack("!H", frame[o + 2:o + 4])[0]
            o += 4
        return frame[o:] if et == 0x0800 else None
    if link in (0, 108):  # NULL / LOOP: 4-byte AF
        if len(frame) < 4:
            return None
        fam = struct.unpack("<I", frame[:4])[0]
        if fam not in (2,):
            fam = struct.unpack(">I", frame[:4])[0]
        return frame[4:] if fam == 2 else None
    if link in (12, 14, 101, 228):  # RAW IPv4-ish
        return frame if frame and (frame[0] >> 4) == 4 else None
    if link == 149:  # PKTAP
        if len(frame) < 8:
            return None
        hlen, _next = struct.unpack("<II", frame[:8])
        dlt = struct.unpack("<I", frame[8:12])[0] if len(frame) >= 12 else 1
        return ip_payload(dlt, frame[hlen:])
    if link == 276:  # LINUX_SLL2
        et = struct.unpack("!H", frame[:2])[0]
        return frame[20:] if et == 0x0800 else None
    if link == 113:  # LINUX_SLL
        et = struct.unpack("!H", frame[14:16])[0]
        return frame[16:] if et == 0x0800 else None
    return None


def tcp_segment(ip):
    if len(ip) < 20 or (ip[0] >> 4) != 4:
        return None
    ihl = (ip[0] & 0x0F) * 4
    total = struct.unpack("!H", ip[2:4])[0]
    if ip[9] != 6 or len(ip) < ihl + 20:
        return None
    src = ".".join(map(str, ip[12:16]))
    dst = ".".join(map(str, ip[16:20]))
    tcp = ip[ihl:total if total >= ihl + 20 else len(ip)]
    sport, dport, seq, _ack = struct.unpack("!HHII", tcp[:12])
    doff = (tcp[12] >> 4) * 4
    flags = tcp[13]
    return src, sport, dst, dport, seq, flags, tcp[doff:]


class Stream:
    """One TCP direction: reassembled bytes with per-offset timestamps."""

    def __init__(self, key):
        self.key = key
        self.segs = {}       # seq -> (ts, data)
        self.isn = None

    def add(self, ts, seq, flags, data):
        if flags & 0x02 and self.isn is None:  # SYN
            self.isn = seq + 1
        if not data:
            return
        if seq not in self.segs or len(data) > len(self.segs[seq][1]):
            self.segs[seq] = (ts, data)

    def assemble(self):
        if not self.segs:
            return b"", []
        seqs = sorted(self.segs)
        base = self.isn if self.isn is not None else seqs[0]
        out = bytearray()
        marks = []          # (offset, ts)
        cursor = base
        gaps = 0
        for s in seqs:
            ts, data = self.segs[s]
            # wrap-safe distance
            d = (s - cursor) & 0xFFFFFFFF
            if d > 0x7FFFFFFF:      # older than cursor: overlap/retransmit
                skip = (cursor - s) & 0xFFFFFFFF
                if skip >= len(data):
                    continue
                data = data[skip:]
            elif d > 0:             # hole
                gaps += 1
                out.extend(b"\x00" * min(d, 1 << 20))
                cursor = s
            marks.append((len(out), ts))
            out.extend(data)
            cursor = (cursor + len(data)) & 0xFFFFFFFF
        return bytes(out), marks, gaps

    @staticmethod
    def ts_at(marks, offset):
        ts = marks[0][1] if marks else 0.0
        for o, t in marks:
            if o <= offset:
                ts = t
            else:
                break
        return ts


# --- PTP/IP (Fuji flavour) --------------------------------------------------

def utf16z(b):
    try:
        s = b.decode("utf-16-le", errors="replace")
    except Exception:
        return ""
    return s.split("\x00", 1)[0]


def find_utf16_name(body):
    """The init packets carry GUID/connection fields of slightly different
    widths (Fuji pads the client GUID with 4 zero bytes; the camera's ack
    starts with a 4-byte connection number). Locate the first plausible
    UTF-16LE ASCII run instead of trusting a fixed offset."""
    for o in range(0, min(48, len(body) - 4), 2):
        if 0x20 <= body[o] < 0x7F and body[o + 1] == 0 and 0x20 <= body[o + 2] < 0x7F and body[o + 3] == 0:
            return o, utf16z(body[o:])
    return None, ""


def u32s(b):
    n = len(b) // 4
    return list(struct.unpack("<" + "I" * n, b[:n * 4]))


def decode_value(data):
    if len(data) == 1:
        return f"0x{data[0]:02X} ({data[0]})"
    if len(data) == 2:
        v = struct.unpack("<H", data)[0]
        s = struct.unpack("<h", data)[0]
        return f"0x{v:04X} ({v}{'' if s == v else f' / {s}'})"
    if len(data) == 4:
        v = struct.unpack("<I", data)[0]
        s = struct.unpack("<i", data)[0]
        return f"0x{v:08X} ({v}{'' if s == v else f' / {s}'})"
    if data and data[0] * 2 + 1 == len(data):  # PTP string
        return f"STR {utf16z(data[1:])!r}"
    return f"{len(data)} B {data[:32].hex()}{'…' if len(data) > 32 else ''}"


def decode_propdesc(data):
    if len(data) < 5:
        return f"{len(data)} B {data.hex()}"
    code, dt = struct.unpack("<HH", data[:4])
    getset = data[4]
    dtn = DATATYPES.get(dt, f"0x{dt:04X}")
    size = {1: 1, 2: 1, 3: 2, 4: 2, 5: 4, 6: 4, 7: 8, 8: 8}.get(dt)
    out = f"{prop_name(code)} type={dtn} {'rw' if getset == 1 else 'ro'}"
    if size and len(data) >= 5 + 2 * size + 1:
        fac = data[5:5 + size]
        cur = data[5 + size:5 + 2 * size]
        form = data[5 + 2 * size]
        out += f" factory={decode_value(fac)} current={decode_value(cur)}"
        o = 6 + 2 * size
        if form == 2 and len(data) >= o + 2:
            n = struct.unpack("<H", data[o:o + 2])[0]
            vals = [decode_value(data[o + 2 + i * size:o + 2 + (i + 1) * size]).split(" ")[0]
                    for i in range(n) if o + 2 + (i + 1) * size <= len(data)]
            out += f" enum[{n}]={vals}"
        elif form == 1 and len(data) >= o + 3 * size:
            lo, hi, st = (data[o:o + size], data[o + size:o + 2 * size], data[o + 2 * size:o + 3 * size])
            out += f" range={decode_value(lo).split(' ')[0]}..{decode_value(hi).split(' ')[0]} step {decode_value(st).split(' ')[0]}"
        else:
            out += f" form={form}"
    return out


def parse_ptpip(blob, marks, direction, port):
    """Yield message dicts from one direction of one PTP/IP connection."""
    o = 0
    n = len(blob)
    # Init packet (client → camera 82 B, camera → client 68 B) — only on 55740.
    if port == 55740 and n >= 8:
        ln = struct.unpack("<I", blob[:4])[0]
        typ = struct.unpack("<I", blob[4:8])[0]
        if ln in (82, 68) and typ in (1, 2) and n >= ln:
            body = blob[8:ln]
            off, name = find_utf16_name(body)
            if typ == 1:
                yield {"t": Stream.ts_at(marks, 0), "dir": direction, "kind": "init",
                       "text": f"init packet {ln} B guid={body[:16].hex()} name={name!r} (name at +{off}) raw={body.hex()}"}
            else:
                yield {"t": Stream.ts_at(marks, 0), "dir": direction, "kind": "init-ack",
                       "text": f"init ack {ln} B conn={body[:4].hex()} guid={body[4:20].hex()} name={name!r} (name at +{off})"}
            o = ln
    if port == 55742:
        yield {"t": Stream.ts_at(marks, 0), "dir": direction, "kind": "video",
               "text": f"video stream {n} B total"}
        return
    while o + 4 <= n:
        ln = struct.unpack("<I", blob[o:o + 4])[0]
        if ln == 8 and blob[o + 4:o + 8] == b"\xff\xff\xff\xff":
            yield {"t": Stream.ts_at(marks, o), "dir": direction, "kind": "goodbye", "text": "goodbye 08 00 00 00 ff ff ff ff"}
            o += 8
            continue
        if ln < 12 or o + ln > n:
            yield {"t": Stream.ts_at(marks, o), "dir": direction, "kind": "junk",
                   "text": f"unparseable at offset {o}: len={ln} remaining={n - o} bytes={blob[o:o + 16].hex()}"}
            break
        typ, code, txid = struct.unpack("<HHI", blob[o + 4:o + 12])
        payload = blob[o + 12:o + ln]
        m = {"t": Stream.ts_at(marks, o), "dir": direction, "kind": TYPES.get(typ, f"type{typ}"),
             "type": typ, "code": code, "txid": txid, "len": ln}
        if typ == 1:
            m["op"] = OPCODES.get(code, f"0x{code:04X}")
            m["params"] = u32s(payload)
        elif typ == 2:
            m["op"] = OPCODES.get(code, f"0x{code:04X}")
            m["data"] = payload
        elif typ == 3:
            m["rc"] = RESPONSES.get(code, f"0x{code:04X}")
            m["params"] = u32s(payload)
        elif typ == 4:
            m["ev"] = EVENTS.get(code, f"0x{code:04X}")
            m["params"] = u32s(payload)
        yield m
        o += ln


def decode_file(path):
    streams = {}
    order = []
    for ts, link, frame in read_capture(path):
        ip = ip_payload(link, frame)
        if ip is None:
            continue
        seg = tcp_segment(ip)
        if seg is None:
            continue
        src, sport, dst, dport, seq, flags, data = seg
        if dport in PTP_PORTS:
            conn = (src, sport, dst, dport)
            direction = "C→"
        elif sport in PTP_PORTS:
            conn = (dst, dport, src, sport)
            direction = "←C"
        else:
            continue
        key = (conn, direction)
        if key not in streams:
            streams[key] = Stream(key)
            order.append(key)
        streams[key].add(ts, seq, flags, data)

    messages = []
    conns = {}
    for key in order:
        conn, direction = key
        blob, marks, gaps = streams[key].assemble()
        conns.setdefault(conn, {"bytes": {}, "gaps": {}})
        conns[conn]["bytes"][direction] = len(blob)
        conns[conn]["gaps"][direction] = gaps
        port = conn[3]
        for m in parse_ptpip(blob, marks, direction, port):
            m["conn"] = conn
            m["port"] = port
            messages.append(m)
    messages.sort(key=lambda m: (m["t"], 0 if m["dir"] == "C→" else 1))
    return conns, messages


# --- rendering -------------------------------------------------------------

def annotate(messages):
    """Attach the pending command's property code to data/resp messages."""
    pending = {}   # (conn, txid) -> cmd message
    for m in messages:
        if m.get("kind") == "cmd":
            pending[(m["conn"], m["txid"])] = m
        elif m.get("kind") in ("data", "resp"):
            m["cmd"] = pending.get((m["conn"], m["txid"]))
    return messages


def fmt_message(m, t0):
    rel = f"+{m['t'] - t0:9.3f}s"
    port = PTP_PORTS.get(m.get("port"), "?")
    head = f"[{rel}] {port:5} {m['dir']} "
    k = m.get("kind")
    if k in ("init", "init-ack", "goodbye", "junk", "video"):
        return head + m["text"]
    if k == "cmd":
        p = m["params"]
        extra = ""
        if m["code"] in (0x1014, 0x1015, 0x1016) and p:
            extra = f" [{prop_name(p[0])}]"
        elif m["code"] == 0x101B and len(p) >= 3:
            extra = f" [handle=0x{p[0]:08X} off={p[1]} size={p[2]}]"
        return head + f"cmd  {m['op']:24} tx={m['txid']:<5} params={[f'0x{x:X}' for x in p]}{extra}"
    if k == "data":
        cmd = m.get("cmd") or {}
        code = m["code"]
        d = m["data"]
        if code == 0x1014:
            body = decode_propdesc(d)
        elif code in (0x1015, 0x1016):
            pc = (cmd.get("params") or [None])[0]
            body = f"[{prop_name(pc) if pc is not None else '?'}] = {decode_value(d)}"
        elif code == 0x902B:
            body = f"{len(d)} B capability blob"
        else:
            body = f"{len(d)} B {d[:24].hex()}{'…' if len(d) > 24 else ''}"
        return head + f"data {m['op']:24} tx={m['txid']:<5} {body}"
    if k == "resp":
        p = m["params"]
        return head + f"resp {m['rc']:24} tx={m['txid']:<5}" + (f" params={[f'0x{x:X}' for x in p]}" if p else "")
    if k == "event":
        return head + f"event {m['ev']:23} tx={m['txid']:<5} params={[f'0x{x:X}' for x in m['params']]}"
    return head + str(m)


def writes_only(messages, t0):
    """One line per SetDevicePropValue: value written and the camera's answer."""
    lines = []
    for m in messages:
        if m.get("kind") == "data" and m["code"] == 0x1016 and m.get("cmd"):
            pc = m["cmd"]["params"][0] if m["cmd"]["params"] else None
            rc = next((r["rc"] for r in messages if r.get("kind") == "resp" and r["conn"] == m["conn"] and r["txid"] == m["txid"]), "?")
            lines.append(f"[+{m['t'] - t0:9.3f}s] SET {prop_name(pc) if pc is not None else '?':32} = {decode_value(m['data']):28} → {rc}")
    return lines


def main(argv):
    if len(argv) < 2 or argv[1] in ("-h", "--help"):
        print(__doc__)
        return 0
    path = argv[1]
    json_out = argv[argv.index("--json") + 1] if "--json" in argv else None
    only_writes = "--writes" in argv
    conns, messages = decode_file(path)
    annotate(messages)
    if not messages:
        print("no PTP/IP traffic on ports 55740/55741/55742 found")
        return 1
    t0 = messages[0]["t"]
    print(f"# {path}: {len(conns)} connection(s), {len(messages)} messages")
    for conn, info in conns.items():
        print(f"#   {conn[0]}:{conn[1]} → {conn[2]}:{conn[3]} ({PTP_PORTS.get(conn[3])}) bytes={info['bytes']} gaps={info['gaps']}")
    if only_writes:
        for line in writes_only(messages, t0):
            print(line)
    else:
        for m in messages:
            print(fmt_message(m, t0))
    if json_out:
        def ser(m):
            d = {k: v for k, v in m.items() if k not in ("cmd", "conn")}
            d["conn"] = list(m["conn"])
            if "data" in d:
                d["data_hex"] = d.pop("data").hex()
            return d
        with open(json_out, "w") as f:
            json.dump([ser(m) for m in messages], f, indent=1)
        print(f"# wrote {json_out}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
