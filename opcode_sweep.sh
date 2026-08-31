#!/bin/bash
# Sweep the camera's command register and record what each value actually does.
#
# Writing 04 00 to characteristic 600655e6 raises an access point, but that
# register takes several commands — Fujifilm's own tooling sends shooting,
# image transfer and firmware update through it — and each raises an access
# point while arming a different service behind it. Nothing documents the
# mapping, so this tries them.
#
# Every step prints as it happens and every opcode ends with a one-line verdict,
# so an interrupted run still says exactly how far it got.
set -u

SSID="FUJIFILM-GFX100RF-41E2"
PASS="VyE+OAEyfdQDy5s+h7DJ"
APP=/Users/junsu/FujiKit/FujiKit.app
BLE_LOG=/Users/junsu/FujiKit/wifi.log
HOME_SSID="${HOME_SSID:-Junsu5G}"
CAMERA_GW_PREFIX="10:e1:8e"       # the camera's own MAC prefix
STAMP=$(date +%Y%m%d-%H%M%S)
OUT=/Users/junsu/FujiKit/sessions/opcodes-$STAMP
mkdir -p "$OUT"
LOG="$OUT/sweep.log"
VERDICTS="$OUT/verdicts.txt"

say() { echo "[$(date +%T)] $*" | tee -a "$LOG"; }
verdict() { echo "$*" | tee -a "$VERDICTS" | tee -a "$LOG"; }

finish() {
  pkill -f 'FujiKit.app/Contents/MacOS/fujikit' 2>/dev/null
  networksetup -setairportnetwork en0 "$HOME_SSID" >/dev/null 2>&1
  echo
  echo "================ VERDICTS ================"
  cat "$VERDICTS" 2>/dev/null || echo "(none recorded)"
  echo "=========================================="
  echo "full logs: $OUT"
}
trap finish EXIT INT TERM

OPCODES="${*:-0100 0200 0300 0400 0500 0600 0700 0800}"
say "sweeping: $OPCODES"
say "ethernet en13: $(ifconfig en13 2>/dev/null | awk '/status/{print $2}' || echo absent)"
if ifconfig en13 2>/dev/null | grep -q "status: active"; then
  say "WARNING: ethernet is up and owns the route to 192.168.0.1 — unplug it or"
  say "         every scan below is really scanning the house router"
fi
networksetup -addpreferredwirelessnetworkatindex en0 "$SSID" 0 WPA2 "$PASS" >/dev/null 2>&1

for op in $OPCODES; do
  echo
  say "=========== opcode $op ==========="
  pkill -f 'FujiKit.app/Contents/MacOS/fujikit' 2>/dev/null

  # The camera shares one radio between Bluetooth and its access point, so it
  # stops advertising while the access point is up. Going back to the house
  # network and waiting lets it give up and start advertising again; without
  # this the next opcode simply never finds the camera.
  networksetup -setairportnetwork en0 "$HOME_SSID" >/dev/null 2>&1
  say "waiting 25s for the camera's Bluetooth to come back"
  sleep 25
  rm -f "$BLE_LOG"

  # --hold keeps the Bluetooth link open while we join and scan.
  open "$APP" --env FUJI_LOG="$BLE_LOG" --args wifi --opcode "$op" --timeout 20 --hold 180
  # The Bluetooth stage takes about 65 seconds end to end — a 20 second scan,
  # then connect, twelve notification subscriptions, the geotag write and only
  # then the trigger. Waiting less than that and calling it a failure is how a
  # working opcode gets recorded as dead.
  say "waiting for the camera to answer (this stage takes about a minute)"
  for i in $(seq 1 150); do
    grep -qE 'passphrase:|declined|never answered|no Fujifilm' "$BLE_LOG" 2>/dev/null && break
    if [ $((i % 20)) = 0 ]; then
      say "  still waiting (${i}s): $(tail -1 "$BLE_LOG" 2>/dev/null | cut -c1-70)"
    fi
    sleep 1
  done
  cp "$BLE_LOG" "$OUT/opcode-$op-ble.log" 2>/dev/null
  STATUS=$(grep -oE 'WiFi status [0-9a-f]+' "$BLE_LOG" 2>/dev/null | tail -1 | awk '{print $3}')

  if ! grep -q 'passphrase:' "$BLE_LOG" 2>/dev/null; then
    REASON=$(grep -oE 'declined[^"]*|never answered[^"]*|no Fujifilm camera found' "$BLE_LOG" 2>/dev/null | tail -1)
    verdict "opcode $op: NO ACCESS POINT (status=${STATUS:-none}) ${REASON:-}"
    continue
  fi
  say "access point up (status=${STATUS:-none}), joining"

  networksetup -setairportnetwork en0 "$SSID" "$PASS" >/dev/null 2>&1
  IP=""; GW=""
  for _ in $(seq 1 25); do
    IP=$(ipconfig getifaddr en0 2>/dev/null || true)
    if [ -n "$IP" ]; then
      # Nudge ARP so the gateway resolves; without a packet it stays incomplete
      # and we cannot tell the camera from the house router.
      ping -c1 -t1 -b en0 192.168.0.1 >/dev/null 2>&1
      GW=$(arp -an 2>/dev/null | grep 'on en0' | grep -m1 '192.168.0.1)' | awk '{print $4}')
      [ -n "$GW" ] && [ "$GW" != "(incomplete)" ] && break
    fi
    sleep 1
  done
  say "joined: en0=${IP:-none} gateway=${GW:-unresolved}"

  case "${GW:-}" in
    "$CAMERA_GW_PREFIX"*)
      say "confirmed on the camera's network, scanning"
      python3 /Users/junsu/FujiKit/portscan.py 192.168.0.1 2>&1 | tee "$OUT/opcode-$op-ports.txt"
      PORTS=$(grep -oE 'OPEN *: .*' "$OUT/opcode-$op-ports.txt" | tail -1 | sed 's/OPEN *: //')
      TRIED=$(grep -oE 'ports tried : [0-9]+' "$OUT/opcode-$op-ports.txt" | tail -1 | awk '{print $4}')
      verdict "opcode $op: AP yes (status=$STATUS), on camera net, tried=${TRIED:-0} ports, OPEN=${PORTS:-none}"
      ;;
    "")
      verdict "opcode $op: AP yes (status=$STATUS) but never got an address — scan skipped"
      ;;
    *)
      verdict "opcode $op: AP yes (status=$STATUS) but en0 sat on gateway $GW (not the camera) — scan skipped"
      ;;
  esac
done

say "sweep finished"
