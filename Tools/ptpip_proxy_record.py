#!/usr/bin/env python3
"""Loopback TCP proxy that records a Fuji PTP/IP session to a pcap file.

    Tools/ptpip_proxy_record.py out.pcap [--listen 55750] [--target 127.0.0.1:55740]
    Tools/ptpip_proxy_record.py out.pcap --demo     # also run a demo client

Point a client at the listen port; every byte is forwarded to the target and
written into a synthetic Ethernet/IPv4/TCP pcap (client 10.0.0.2 → camera
192.168.0.1:55740) that Tools/ptpip_decode.py can read. No root, no BPF —
this is how the decoder is validated against Tools/fuji_mock.py without a
camera. `--demo` opens one connection through the proxy and sends the init
packet, OpenSession, GetDevicePropValue(0xD001), SetDevicePropValue(0xD001=1),
CloseSession and the goodbye, then exits.
"""
import socket
import struct
import sys
import threading
import time

LOCK = threading.Lock()


class PcapWriter:
    def __init__(self, path):
        self.f = open(path, "wb")
        self.f.write(struct.pack("<IHHiIII", 0xA1B2C3D4, 2, 4, 0, 0, 262144, 1))
        self.seq = {}

    MSS = 1460

    def frame(self, src, sport, dst, dport, payload, flags=0x18):
        # One recv() can return far more than an IPv4 packet may carry
        # (total length is 16 bits); emit MSS-sized segments like a real link.
        for i in range(0, len(payload), self.MSS):
            self._segment(src, sport, dst, dport, payload[i:i + self.MSS], flags)

    def _segment(self, src, sport, dst, dport, payload, flags):
        key = (src, sport, dst, dport)
        seq = self.seq.get(key, 1000)
        tcp = struct.pack("!HHIIBBHHH", sport, dport, seq, 0, 5 << 4, flags, 65535, 0, 0) + payload
        self.seq[key] = (seq + len(payload)) & 0xFFFFFFFF
        total = 20 + len(tcp)
        ip = struct.pack("!BBHHHBBH4s4s", 0x45, 0, total, 0, 0, 64, 6, 0,
                         socket.inet_aton(src), socket.inet_aton(dst)) + tcp
        eth = b"\x02" * 6 + b"\x04" * 6 + b"\x08\x00"
        frame = eth + ip
        ts = time.time()
        with LOCK:
            self.f.write(struct.pack("<IIII", int(ts), int((ts % 1) * 1e6), len(frame), len(frame)))
            self.f.write(frame)
            self.f.flush()


def pump(src_sock, dst_sock, writer, addr):
    while True:
        try:
            data = src_sock.recv(65536)
        except OSError:
            data = b""
        if not data:
            try:
                dst_sock.shutdown(socket.SHUT_WR)
            except OSError:
                pass
            return
        writer.frame(*addr, data)
        try:
            dst_sock.sendall(data)
        except OSError:
            return


def serve(listen_port, target, writer, once=False):
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", listen_port))
    srv.listen(4)
    print(f"proxy: 127.0.0.1:{listen_port} → {target[0]}:{target[1]}", flush=True)
    cport = 50000
    while True:
        c, _ = srv.accept()
        t = socket.create_connection(target)
        cport += 1
        # The pcap always shows the camera's real command port so the decoder
        # recognises the stream whatever port the mock was moved to.
        up = threading.Thread(target=pump, args=(c, t, writer, ("10.0.0.2", cport, "192.168.0.1", 55740)), daemon=True)
        down = threading.Thread(target=pump, args=(t, c, writer, ("192.168.0.1", 55740, "10.0.0.2", cport)), daemon=True)
        up.start(); down.start()
        if once:
            up.join(); down.join()
            return


def container(typ, code, txid, params=b"", data=b""):
    body = struct.pack("<HHI", typ, code, txid) + params + data
    return struct.pack("<I", 4 + len(body)) + body


def demo(port):
    s = socket.create_connection(("127.0.0.1", port))
    def rx(n):
        out = b""
        while len(out) < n:
            chunk = s.recv(n - len(out))
            if not chunk:
                return out
            out += chunk
        return out
    def rx_container():
        hdr = rx(4)
        ln = struct.unpack("<I", hdr)[0]
        return hdr + rx(ln - 4)
    name = "FujiWirelessMac".encode("utf-16-le")
    init = struct.pack("<II", 82, 1) + bytes(range(16)) + name + b"\x00" * (82 - 24 - len(name))
    s.sendall(init); rx(68)
    s.sendall(container(1, 0x1002, 1, struct.pack("<I", 1))); rx_container()
    s.sendall(container(1, 0x1015, 2, struct.pack("<I", 0xD001)))
    rx_container(); rx_container()                       # data + resp
    s.sendall(container(1, 0x1016, 3, struct.pack("<I", 0xD001)))
    s.sendall(container(2, 0x1016, 3, data=struct.pack("<H", 1))); rx_container()
    s.sendall(container(1, 0x1003, 4)); rx_container()
    s.sendall(b"\x08\x00\x00\x00\xff\xff\xff\xff")
    s.close()


def main(argv):
    if len(argv) < 2 or argv[1] in ("-h", "--help"):
        print(__doc__); return 0
    out = argv[1]
    listen = int(argv[argv.index("--listen") + 1]) if "--listen" in argv else 55750
    tgt = argv[argv.index("--target") + 1] if "--target" in argv else "127.0.0.1:55740"
    host, port = tgt.rsplit(":", 1)
    writer = PcapWriter(out)
    if "--demo" in argv:
        th = threading.Thread(target=serve, args=(listen, (host, int(port)), writer, True), daemon=True)
        th.start(); time.sleep(0.3)
        demo(listen)
        th.join(5)
        print(f"demo done → {out}")
        return 0
    serve(listen, (host, int(port)), writer)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
