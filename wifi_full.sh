#!/bin/bash
# One full wireless validation cycle. Evidence-preserving: every CLI log is
# appended to wifi_all.log before anything overwrites it.
SSID="FUJIFILM-GFX100RF-41E2"
PASS="VyE+OAEyfdQDy5s+h7DJ"
LOG=/Users/junsu/FujiKit/wifi.log
ALL=/Users/junsu/FujiKit/wifi_all.log
pkill -f 'FujiKit.app/Contents/MacOS/fujikit' 2>/dev/null
# a stale association to the previous AP instance carries no traffic — drop it
networksetup -removepreferredwirelessnetwork en0 "$SSID" >/dev/null 2>&1
sleep 1
networksetup -addpreferredwirelessnetworkatindex en0 "$SSID" 0 WPA2 "$PASS" >/dev/null 2>&1
for i in $(seq 1 20); do
  [ -f "$LOG" ] && { echo "===== iteration $i ====="; cat "$LOG"; } >> "$ALL"
  rm -f "$LOG"
  open /Users/junsu/FujiKit/FujiKit.app --env FUJI_LOG="$LOG" --args wifi-connect --timeout 15
  for _ in $(seq 1 40); do
    if grep -q 'SSID:' "$LOG" 2>/dev/null; then
      # AP is up RIGHT NOW — rejoin immediately while the camera is waiting
      networksetup -setairportnetwork en0 "$SSID" "$PASS" >/dev/null 2>&1
      echo "JOIN_ISSUED at $(date +%T)"
      exit 0
    fi
    pgrep -qf 'FujiKit.app/Contents/MacOS/fujikit' || break
    sleep 2
  done
  sleep 2
done
echo "BLE_NEVER_FOUND"
exit 1
