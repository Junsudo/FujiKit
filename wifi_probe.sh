#!/bin/bash
# ONE instrumented cycle. Every sample records WHICH network en0 is on, so the
# result is self-validating: probes only count if ssid = the camera's.
SSID="FUJIFILM-GFX100RF-41E2"
PASS="VyE+OAEyfdQDy5s+h7DJ"
APP=/Users/junsu/FujiKit/FujiKit.app
LOG=/Users/junsu/FujiKit/wifi.log
EVID=/Users/junsu/FujiKit/evidence.log
pkill -f 'FujiKit.app/Contents/MacOS/fujikit' 2>/dev/null; sleep 1
rm -f "$LOG" "$EVID"
ts() { date +%T; }
curssid() { ipconfig getsummary en0 2>/dev/null | awk -F' : ' '/^  SSID/{print $2; exit}'; }
echo "$(ts) cycle start (ethernet should be unplugged)" >> "$EVID"
ifconfig en13 2>/dev/null | grep -q "status: active" && echo "$(ts) WARNING: en13 still active" >> "$EVID"
open "$APP" --env FUJI_LOG="$LOG" --args wifi-connect --timeout 20
alive() { pgrep -qf 'FujiKit.app/Contents/MacOS/fujikit'; }
for _ in $(seq 1 45); do
  grep -q 'SSID:' "$LOG" 2>/dev/null && break
  alive || { echo "$(ts) CLI exited before trigger" >> "$EVID"; cat "$LOG" >> "$EVID"; exit 1; }
  sleep 1
done
grep -q 'SSID:' "$LOG" 2>/dev/null || { echo "$(ts) BLE stage never reached SSID" >> "$EVID"; cat "$LOG" >> "$EVID"; pkill -f 'FujiKit.app/Contents/MacOS/fujikit'; exit 1; }
echo "$(ts) AP TRIGGERED — issuing join" >> "$EVID"
networksetup -setairportnetwork en0 "$SSID" "$PASS" >> "$EVID" 2>&1
echo "$(ts) join command returned, ssid now: $(curssid)" >> "$EVID"
for i in $(seq 1 60); do
  ip=$(ipconfig getifaddr en0 2>/dev/null || echo none)
  s=$(curssid)
  src=$(ipconfig getifaddr en0 2>/dev/null || echo 0.0.0.0)
  p0=$(nc -z -G 1 -s "$src" 192.168.0.1 55740 2>/dev/null && echo open || echo closed)
  echo "$(ts) ip=$ip ssid=${s:-none} 55740=$p0" >> "$EVID"
  # if we fell back to another network, force the camera SSID again
  if [ -n "$s" ] && [ "$s" != "$SSID" ]; then
    networksetup -setairportnetwork en0 "$SSID" "$PASS" >/dev/null 2>&1
    echo "$(ts) rejoin issued (was on $s)" >> "$EVID"
  fi
  grep -qE 'thumbnail pulled|failed:' "$LOG" 2>/dev/null && break
  alive || break
  sleep 2
done
echo "$(ts) instrument window over, ssid: $(curssid)" >> "$EVID"
for _ in $(seq 1 90); do alive || break; sleep 2; done
echo "==== CLI LOG ===="; cat "$LOG" 2>/dev/null
echo "==== EVIDENCE ===="; cat "$EVID"
