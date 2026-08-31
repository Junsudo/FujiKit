#!/bin/bash
# Bring the camera's access point up over BLE, join it, then let Fujifilm's own
# SDK do the connecting. The SDK is the reference implementation: whatever it
# puts on the wire is the handshake our Swift client has to reproduce, so this
# run is worth capturing.
#
#   ./sdk_wireless.sh          normal
#   sudo ./sdk_wireless.sh     also records the packets
set -u

SSID="FUJIFILM-GFX100RF-41E2"
PASS="VyE+OAEyfdQDy5s+h7DJ"
APP=/Users/junsu/FujiKit/FujiKit.app
BLE_LOG=/Users/junsu/FujiKit/wifi.log
STAMP=$(date +%Y%m%d-%H%M%S)
OUT=/Users/junsu/FujiKit/sessions/sdk-$STAMP
mkdir -p "$OUT"
LOG="$OUT/session.log"

say() { echo "[$(date +%T)] $*" | tee -a "$LOG"; }

TCPDUMP_PID=""
if [ "$(id -u)" = "0" ]; then
  tcpdump -i en0 -n -s0 -w "$OUT/capture.pcap" >/dev/null 2>&1 &
  TCPDUMP_PID=$!
  say "capturing packets → $OUT/capture.pcap"
else
  say "no packet capture (run with sudo to record the handshake)"
fi
cleanup() {
  [ -n "$TCPDUMP_PID" ] && kill "$TCPDUMP_PID" 2>/dev/null
  pkill -f 'FujiKit.app/Contents/MacOS/fujikit' 2>/dev/null
}
trap cleanup EXIT INT TERM

networksetup -addpreferredwirelessnetworkatindex en0 "$SSID" 0 WPA2 "$PASS" >/dev/null 2>&1

for attempt in 1 2 3 4; do
  say "--- attempt $attempt ---"
  pkill -f 'FujiKit.app/Contents/MacOS/fujikit' 2>/dev/null
  sleep 1
  rm -f "$BLE_LOG"

  # Ask the camera for its access point. The `wifi` command does the BLE
  # handshake, writes the trigger and exits, which is all we need here.
  open "$APP" --env FUJI_LOG="$BLE_LOG" --args wifi --timeout 15
  for _ in $(seq 1 30); do
    grep -q 'passphrase:' "$BLE_LOG" 2>/dev/null && break
    sleep 1
  done
  if ! grep -q 'passphrase:' "$BLE_LOG" 2>/dev/null; then
    say "camera did not bring its access point up — power-cycle it and wait"
    cat "$BLE_LOG" >> "$LOG" 2>/dev/null
    sleep 10
    continue
  fi
  say "access point is up, joining"

  networksetup -setairportnetwork en0 "$SSID" "$PASS" >>"$LOG" 2>&1
  # The join command returns before DHCP has finished; searching then means
  # searching a network we are not yet on.
  for _ in $(seq 1 15); do
    IP=$(ipconfig getifaddr en0 2>/dev/null || true)
    [ -n "${IP:-}" ] && break
    sleep 1
  done
  say "joined, en0 = ${IP:-none}, gateway $(arp -an 2>/dev/null | grep -m1 '192.168.0.1)' | awk '{print $4}')"
  if [ -z "${IP:-}" ]; then
    say "never got an address from the camera — retrying"
    continue
  fi

  # Let the official SDK try, both ways: straight at the camera's address and
  # by its own local-segment search.
  for target in 192.168.0.1 ""; do
    say "XSDK_Detect ${target:-(local segment)} (en0=$(ipconfig getifaddr en0 2>/dev/null || echo none))"
    ( cd /Users/junsu/FujiKit && python3 sdk_detect.py $target ) 2>&1 | tee -a "$LOG"
    grep -q "CONNECTED over WiFi" "$LOG" && { say "SUCCESS"; exit 0; }
  done

  say "attempt $attempt found nothing"
done

say "done — results in $OUT"
