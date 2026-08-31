#!/usr/bin/env python3
"""Find which ports the camera is listening on, and say how far it got.

The camera only holds its access point open for a short while, so this scan
will often be cut off part-way. That is fine as long as it is honest about it:
every result below states how many ports were actually tried, which ones
answered, and what the failures were. A silent empty result would otherwise
read as "the camera is listening nowhere" when it might mean "we never got to
ask".
"""
import errno as errno_module
import signal
import socket
import subprocess
import sys
import threading
import time
from queue import Queue

HOST = sys.argv[1] if len(sys.argv) > 1 else "192.168.0.1"

# The camera's access point and the house router both serve 192.168.0.x, and
# the routing table sends 192.168.0.1 out the wired interface — verified with
# `route -n get`. A socket left to the routing table therefore scans the router
# while we believe we are scanning the camera. IP_BOUND_IF forces the traffic
# out WiFi regardless, which is what the Swift client already does.
IP_BOUND_IF = 25

LIKELY = [80, 443, 554, 5000, 8000, 8080, 8443, 9000,
          15740, 51540, 51541, 51542, 51550, 51552, 51560, 51562,
          55740, 55741, 55742, 55743]

open_ports = []
errors = {}
tried = 0
last_port = 0
lock = threading.Lock()
started = time.time()


def wifi_address():
    try:
        return subprocess.check_output(["ipconfig", "getifaddr", "en0"],
                                       text=True).strip()
    except subprocess.CalledProcessError:
        return None


try:
    IFINDEX = socket.if_nametoindex("en0")
except OSError:
    IFINDEX = 0
SOURCE = wifi_address()


def probe(port):
    """One connection attempt. Returns True if the port answered."""
    global tried, last_port
    answered = False
    try:
        s = socket.socket()
        s.settimeout(1.0)
        try:
            if IFINDEX:
                s.setsockopt(socket.IPPROTO_IP, IP_BOUND_IF, IFINDEX)
            result = s.connect_ex((HOST, port))
            if result == 0:
                answered = True
            elif result not in (errno_module.ECONNREFUSED,):
                with lock:
                    errors[result] = errors.get(result, 0) + 1
        finally:
            s.close()
    except OSError as error:
        with lock:
            errors[error.errno] = errors.get(error.errno, 0) + 1
    with lock:
        tried += 1
        last_port = max(last_port, port)
        if answered:
            open_ports.append(port)
    if answered:
        print(f"  OPEN {port}", flush=True)
    return answered


def summarise(reason):
    elapsed = time.time() - started
    named = {errno_module.errorcode.get(k, k): v for k, v in sorted(errors.items())}
    print(f"\n=== scan summary ({reason}) ===", flush=True)
    print(f"  target      : {HOST} via en0 (index {IFINDEX}, address {SOURCE or 'none'})", flush=True)
    print(f"  ports tried : {tried} of 65535, highest reached {last_port}", flush=True)
    print(f"  elapsed     : {elapsed:.1f}s", flush=True)
    print(f"  OPEN        : {sorted(open_ports) if open_ports else 'none'}", flush=True)
    # Refusals are the useful negative — they prove the host is there and said
    # no. Anything else means the probe never really got asked.
    if named:
        print(f"  other errors: {named}", flush=True)
        print("  (refusals are omitted: those are real answers. The errors above "
              "mean those probes never reached the camera.)", flush=True)
    else:
        print("  every closed port was a clean refusal, so the camera answered "
              "all of them", flush=True)


def worker(queue):
    while True:
        port = queue.get()
        try:
            if port is None:
                return
            probe(port)
        finally:
            queue.task_done()


def main():
    signal.signal(signal.SIGTERM, lambda *_: (summarise("terminated"), sys.exit(0)))

    print(f"scanning {HOST} over en0 (index {IFINDEX}, address {SOURCE or 'none'})",
          flush=True)
    if not IFINDEX:
        print("  en0 not found — probes would leave by the wired interface, aborting",
              flush=True)
        return 1

    print(f"first pass: {len(LIKELY)} ports worth knowing about", flush=True)
    for port in LIKELY:
        probe(port)
    print(f"first pass done ({tried} tried): "
          f"{sorted(open_ports) if open_ports else 'nothing answered'}", flush=True)

    rest = [p for p in range(1, 65536) if p not in LIKELY]
    print(f"second pass: remaining {len(rest)} ports", flush=True)

    queue = Queue()
    # 400 threads each holding a socket ran the process out of file descriptors;
    # 120 stays well inside the limit.
    threads = [threading.Thread(target=worker, args=(queue,), daemon=True)
               for _ in range(120)]
    for t in threads:
        t.start()

    # Feed in blocks so progress is visible and an interrupted scan still says
    # how far it reached.
    try:
        block = 4000
        for start in range(0, len(rest), block):
            chunk = rest[start:start + block]
            for p in chunk:
                queue.put(p)
            queue.join()
            print(f"  … {tried}/65535 tried (through port {chunk[-1]}), "
                  f"open so far: {sorted(open_ports) or 'none'}", flush=True)
    except KeyboardInterrupt:
        summarise("interrupted")
        return 0

    for _ in threads:
        queue.put(None)

    summarise("complete")
    return 0


if __name__ == "__main__":
    sys.exit(main())
