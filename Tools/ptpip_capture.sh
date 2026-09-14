#!/bin/bash
# Capture an iPhone's Wi-Fi traffic to the camera's PTP/IP ports from a Mac.
#
#   sudo Tools/ptpip_capture.sh [UDID] [out.pcap]
#
# The iPhone is plugged into this Mac by USB (tap "Trust" on the phone).
# `rvictl -s` creates a remote virtual interface (rvi0) that mirrors every
# packet the phone sends or receives, including its Wi-Fi link to the camera
# SoftAP; tcpdump then records ports 55740/55741/55742 to a pcap. Ctrl-C
# stops the capture and tears the interface down. Decode the result with
# Tools/ptpip_decode.py.
#
# Needs root for tcpdump (BPF devices are root-only unless ChmodBPF is
# installed). rvictl lives in /Library/Apple/usr/bin (Xcode / CLT).
set -euo pipefail

RVICTL=/Library/Apple/usr/bin/rvictl
[ -x "$RVICTL" ] || { echo "rvictl not found at $RVICTL — install Xcode command line tools"; exit 1; }

UDID="${1:-}"
OUT="${2:-ptpip-$(date +%Y%m%d-%H%M%S).pcap}"

if [ -z "$UDID" ]; then
  # system_profiler prints the phone's serial without the dash rvictl wants
  # after the first 8 characters (00008030-000A...). Insert it when missing.
  UDID=$(system_profiler SPUSBDataType 2>/dev/null | awk '/iPhone|iPad/{f=1} f && /Serial Number:/{print $3; exit}')
  if [ -z "$UDID" ]; then
    echo "no iPhone/iPad on USB — plug it in, unlock it, tap Trust, then retry (or pass the UDID)"; exit 1
  fi
  if [[ "$UDID" != *-* && ${#UDID} -ge 24 ]]; then UDID="${UDID:0:8}-${UDID:8}"; fi
fi
echo "device UDID: $UDID"

IFACE=$("$RVICTL" -s "$UDID" 2>&1 | tee /dev/stderr | sed -n 's/.*interface \(rvi[0-9]*\).*/\1/p' | head -1)
[ -n "$IFACE" ] || { echo "rvictl did not create an interface (is the phone trusted and unlocked?)"; exit 1; }
trap '"$RVICTL" -x "$UDID" >/dev/null 2>&1 || true; echo; echo "capture stopped → $OUT"; ls -l "$OUT" 2>/dev/null || true' EXIT

echo "capturing on $IFACE → $OUT   (connect the iPhone app to the camera now; Ctrl-C to stop)"
# -s 0 whole packets, -U flush per packet so a crash still leaves data.
exec tcpdump -i "$IFACE" -n -s 0 -U -w "$OUT" 'tcp port 55740 or tcp port 55741 or tcp port 55742'
