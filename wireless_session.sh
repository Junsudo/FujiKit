#!/bin/bash
# Full offline capture of one GFX100RF wireless attempt.
#
# Run this with the Mac offline (ethernet unplugged) — the camera's access point
# shares the home router's 192.168.0.x range, so with both up the packets go to
# the wrong place. Everything lands in one timestamped log so the run can be
# analysed afterwards, once the Mac is back online.
#
#   ./wireless_session.sh              normal run
#   sudo ./wireless_session.sh         also captures packets with tcpdump
#
# The camera must be ON. If its Bluetooth does not answer, the script says so
# and retries — power-cycling the camera between attempts is what clears a
# stuck radio.

set -u

SSID="FUJIFILM-GFX100RF-41E2"
PASS="VyE+OAEyfdQDy5s+h7DJ"
APP=/Users/junsu/FujiKit/FujiKit.app
BIN_LOG=/Users/junsu/FujiKit/wifi.log
STAMP=$(date +%Y%m%d-%H%M%S)
OUT=/Users/junsu/FujiKit/sessions/$STAMP
mkdir -p "$OUT"
LOG="$OUT/session.log"
PCAP="$OUT/capture.pcap"

say() { echo "[$(date +%T)] $*" | tee -a "$LOG"; }
snapshot() {
  {
    echo "=== $1 ==="
    echo "-- interfaces --"
    ifconfig en0 2>/dev/null | grep -E "status|inet "
    ifconfig en13 2>/dev/null | grep -E "status|inet "
    echo "-- default routes --"
    netstat -rn 2>/dev/null | grep '^default'
    echo "-- arp for 192.168.0.1 --"
    arp -a 2>/dev/null | grep "192.168.0.1)"
    echo "-- airport --"
    system_profiler SPAirPortDataType 2>/dev/null | grep -A3 "Current Network" | head -5
  } >> "$OUT/network-$1.txt" 2>&1
}

say "session $STAMP starting, output in $OUT"
say "ethernet en13 status: $(ifconfig en13 2>/dev/null | awk '/status/{print $2}')"
if ifconfig en13 2>/dev/null | grep -q "status: active"; then
  say "WARNING: ethernet is still active — unplug it, the camera shares its subnet"
fi
snapshot before

# Packet capture, only possible as root. Optional: the application-level log
# below records the same handshake, the capture just adds the raw frames.
TCPDUMP_PID=""
if [ "$(id -u)" = "0" ]; then
  tcpdump -i en0 -n -s0 -w "$PCAP" >/dev/null 2>&1 &
  TCPDUMP_PID=$!
  say "packet capture running (pid $TCPDUMP_PID) → $PCAP"
else
  say "no packet capture (run with sudo to add one)"
fi

cleanup() {
  [ -n "$TCPDUMP_PID" ] && kill "$TCPDUMP_PID" 2>/dev/null
  pkill -f 'FujiKit.app/Contents/MacOS/fujikit' 2>/dev/null
}
trap cleanup EXIT INT TERM

alive() { pgrep -qf 'FujiKit.app/Contents/MacOS/fujikit'; }

# Make sure the camera network is known to macOS before we need it: joining a
# hidden AP is slow enough that the camera can give up mid-join.
networksetup -addpreferredwirelessnetworkatindex en0 "$SSID" 0 WPA2 "$PASS" >>"$LOG" 2>&1
say "camera network registered as preferred index 0"

ATTEMPTS=${1:-6}
for attempt in $(seq 1 "$ATTEMPTS"); do
  say "--- attempt $attempt/$ATTEMPTS ---"
  pkill -f 'FujiKit.app/Contents/MacOS/fujikit' 2>/dev/null
  sleep 2
  rm -f "$BIN_LOG"

  open "$APP" --env FUJI_LOG="$BIN_LOG" --args wifi-monitor --timeout 15 --for 120

  # Follow the run to completion, mirroring its output into the session log.
  LAST=0
  for _ in $(seq 1 200); do
    if [ -f "$BIN_LOG" ]; then
      NOW=$(wc -l < "$BIN_LOG" 2>/dev/null || echo 0)
      if [ "$NOW" -gt "$LAST" ]; then
        sed -n "$((LAST+1)),${NOW}p" "$BIN_LOG" | tee -a "$LOG"
        LAST=$NOW
      fi
    fi
    grep -q 'thumbnail pulled' "$BIN_LOG" 2>/dev/null && break
    alive || break
    sleep 2
  done
  [ -f "$BIN_LOG" ] && cp "$BIN_LOG" "$OUT/attempt-$attempt.log"
  snapshot "after-attempt-$attempt"

  if grep -q 'thumbnail pulled' "$BIN_LOG" 2>/dev/null; then
    say "SUCCESS — wireless transfer completed on attempt $attempt"
    break
  fi
  if grep -q 'never answered the WiFi request' "$BIN_LOG" 2>/dev/null; then
    say "camera did not answer over Bluetooth — power-cycle the camera now, retrying in 20s"
    sleep 20
  else
    say "attempt $attempt did not reach a transfer, retrying in 5s"
    sleep 5
  fi
done

cleanup
snapshot after

{
  echo
  echo "=== summary ==="
  echo "channels the camera used:"
  grep -oE '\[(udp|tcp)[0-9]+\]|(udp|tcp)[0-9]+:' "$LOG" 2>/dev/null | sort -u
  echo "wifi status codes seen:"
  grep -oE 'A68E3F66[^>]*> [0-9a-f]+' "$LOG" 2>/dev/null | sort -u
  echo "PTP port:"
  grep -E 'tcp55740|PTP port' "$LOG" 2>/dev/null | tail -3
} | tee -a "$LOG"

say "done — give the whole folder to Claude for analysis:"
say "  $OUT"
