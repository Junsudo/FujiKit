#!/bin/bash
# Capture the wire traffic of Fujifilm's own XApp while it fires the shutter
# over the camera's SoftAP. This is the one piece of ground truth nobody has
# published: no open-source client has ever driven a 2023+ Fuji body's
# shutter over this transport, so the only way to learn the sequence is to
# watch the app that can.
#
# No jailbreak, no root, no extra hardware. Apple's Remote Virtual Interface
# mirrors an attached iPhone's network stack onto this Mac as a capture-only
# interface; the phone stays on the camera's Wi-Fi while it is plugged in,
# because USB does not change its network selection.
#
# usage: ./capture-xapp.sh [seconds]     (default 120)
set -u
SECONDS_TO_CAPTURE="${1:-120}"
OUT="$HOME/Desktop/xapp-capture-$(date +%Y%m%d-%H%M%S).pcap"

echo "1. Plug the iPhone into this Mac and unlock it (trust the computer if asked)."
UDID=$(system_profiler SPUSBDataType 2>/dev/null | awk '/iPhone/{f=1} f&&/Serial Number:/{print $3; exit}')
if [ -z "$UDID" ]; then
  echo "   No iPhone found on USB. Plug it in, unlock it, then run this again."
  exit 1
fi
echo "   found iPhone $UDID"

echo "2. Starting the virtual capture interface (needs your password)…"
sudo /Library/Apple/usr/bin/rvictl -s "$UDID" || exit 1
IFACE=$(ifconfig -l | tr ' ' '\n' | grep '^rvi' | tail -1)
if [ -z "$IFACE" ]; then echo "   rvi interface did not appear"; exit 1; fi
echo "   capturing on $IFACE"

echo "3. NOW, on the phone: open XApp, connect to the camera, go to remote"
echo "   shooting, and TAKE A PHOTO. Also try movie record and a focus pull."
echo "   Capturing for ${SECONDS_TO_CAPTURE}s → $OUT"

# 55740 is the command channel, 55741 events, 55742 liveview. The liveview
# stream would swamp the file, so only the command channel is kept — that is
# where the capture sequence lives.
sudo /usr/sbin/tcpdump -i "$IFACE" -s 0 -w "$OUT" \
     "host 192.168.0.1 and tcp port 55740" &
TCPDUMP_PID=$!
sleep "$SECONDS_TO_CAPTURE"
sudo kill "$TCPDUMP_PID" 2>/dev/null
wait "$TCPDUMP_PID" 2>/dev/null

sudo /Library/Apple/usr/bin/rvictl -x "$UDID" >/dev/null 2>&1
echo
echo "Done: $OUT"
echo "Size: $(du -h "$OUT" 2>/dev/null | cut -f1)"
echo "Hand that file back and the capture sequence can be read straight out of it."
