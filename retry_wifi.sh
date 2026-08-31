#!/bin/bash
# Keep retrying wifi-connect until BLE finds the camera and the AP comes up.
LOG=/Users/junsu/FujiKit/wifi.log
for i in $(seq 1 12); do
  rm -f "$LOG"
  open /Users/junsu/FujiKit/FujiKit.app --env FUJI_LOG="$LOG" --args wifi-connect --timeout 15
  # wait for this run to either die at the scan or reach the AP stage
  for _ in $(seq 1 40); do
    grep -q 'SSID:' "$LOG" 2>/dev/null && exit 0        # AP up — join window open
    pgrep -qf 'FujiKit.app/Contents/MacOS/fujikit' || break
    sleep 2
  done
  grep -q 'SSID:' "$LOG" 2>/dev/null && exit 0
  sleep 2
done
exit 1
