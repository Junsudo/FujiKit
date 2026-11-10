#!/bin/zsh
# One camera session for everything not yet proven on a GFX100RF.
#
#   Tools/drive/run-all.sh            all steps, asks for hands where needed
#   Tools/drive/run-all.sh --no-hands only what runs without touching the camera
#
# Camera: USB cable, USB TETHER SHOOTING AUTO, STILL switch, a card with room.
# Takes about 12 minutes plus the hand steps. Everything lands in
# ~/FujiTest/<date-time>; summary.txt is the part to read.
#
# What it protects: every still setting is saved before the first step and
# written back at the end (restore), the app's own preferences are exported and
# imported back, and shots go into the run folder, not the usual one.
set -u
HANDS=1
[[ "${1:-}" == "--no-hands" ]] && HANDS=0

ROOT=${0:A:h:h:h}
RUN=$HOME/FujiTest/$(date +%Y%m%d-%H%M%S)
APP=$HOME/Applications/FujiUSB.app/Contents/MacOS/FujiUSB
CLI=$ROOT/.build/debug/fuji-cli
DOMAIN=dev.junsu.fujiusb
LIVELOG="$HOME/Library/Application Support/FujiWireless/liveview.log"
mkdir -p "$RUN/shots"
cp "$ROOT"/Tools/drive/0*.txt "$RUN/"
SUMMARY=$RUN/summary.txt
: > "$SUMMARY"

note() { print -- "$*" | tee -a "$SUMMARY"; }
ask() {
  (( HANDS )) || return 1
  print -n -- "\n>>> $1  [Enter: done, s: skip] "
  read -r reply
  [[ "$reply" != s ]]
}

cli() {   # cli <name> <script>
  note "\n== $1"
  ( cd "$RUN" && timeout 300 "$CLI" xsdk-probe --usb --script "$RUN/$2" ) > "$RUN/$1.log" 2>&1
  local code=$?
  (( code == 0 )) || note "exit $code"
  grep -E -i "error|fail|busy|restore|still different|snapshot|clock|zone|limits|frame|transparent|changed|mode " "$RUN/$1.log" \
    | grep -v "^PASS" | head -40 | tee -a "$SUMMARY"
  sleep 3
}

app() {   # app <script> [timeout]
  note "\n== app ${1%.txt}"
  FUJI_TETHER_DRIVE="$RUN/$1" timeout "${2:-240}" "$APP" > "$RUN/${1%.txt}.out" 2>&1
  local code=$?
  (( code == 0 )) || note "exit $code (124 = timed out)"
  grep -E "state|banner|show |no option|unknown|connected" "$RUN/$1.log" 2>/dev/null | cut -c1-400 | tee -a "$SUMMARY"
  [[ -f "$RUN/$1.log" ]] || note "no log: the app never reached the camera"
  sleep 4
}

# --- before
if pgrep -x FujiWireless >/dev/null; then print "FujiWireless is running: quit it first."; exit 1; fi
if pgrep -x FujiUSB >/dev/null; then osascript -e 'quit app "FujiUSB"'; sleep 3; fi
( cd "$ROOT" && swift build --product fuji-cli >/dev/null ) || { print "fuji-cli did not build"; exit 1; }
# Without the model table beside it the SDK falls back to a generic body and
# most settings answer API_NOTFOUND.
cp "$ROOT/Vendor/FujiXSDK/macOS/XSDK.DAT" "${CLI:h}/"
defaults export $DOMAIN "$RUN/prefs-before.plist" 2>/dev/null
defaults write $DOMAIN tether.folder -string "$RUN/shots"
livestart=$( [[ -f "$LIVELOG" ]] && wc -c < "$LIVELOG" || print 0 )

finish() {
  note "\n== putting the camera and the app back"
  pgrep -x FujiUSB >/dev/null && { osascript -e 'quit app "FujiUSB"'; sleep 3; }
  cat > "$RUN/99-restore.txt" <<EOF
forceshoot
wait 1000
priority 2
restore $RUN/before.json
snapshot $RUN/after.json
forceshoot
wait 1500
priority 1
prio
EOF
  [[ -s "$RUN/before.json" ]] && cli 99-restore 99-restore.txt
  # The whole domain goes, then comes back exactly as exported.
  defaults delete $DOMAIN 2>/dev/null
  [[ -f "$RUN/prefs-before.plist" ]] && defaults import $DOMAIN "$RUN/prefs-before.plist"
  [[ -f "$LIVELOG" ]] && tail -c +$((livestart + 1)) "$LIVELOG" > "$RUN/liveview.log"
  if [[ -s "$RUN/liveview.log" ]]; then note "\n== liveview (one line per 10 s)"; tee -a "$SUMMARY" < "$RUN/liveview.log"; fi
  note "\nshots: $(ls "$RUN/shots" 2>/dev/null | wc -l | tr -d ' ') files"
  note "folder: $RUN"
  cat <<'EOF' | tee -a "$SUMMARY"

Still by hand, outside this run:
  - the wireless app: start FujiWireless yourself; it cuts this Mac's Wi-Fi
EOF
}
trap finish EXIT
trap 'exit 130' INT

# --- 0. what the camera holds now
printf "priority 2\nsnapshot $RUN/before.json\npriority 1\n" > "$RUN/00-snapshot.txt"
cli 00-snapshot 00-snapshot.txt
[[ -s "$RUN/before.json" ]] || { note "No camera: check the cable and USB TETHER SHOOTING AUTO."; exit 1; }

# --- 1. SDK calls from the terminal: busy bits, clock, zones, limiter, changed
cli 06-sdk 06-sdk-experiments.txt

# --- 2. the app, least invasive first
app 01-liveview.txt
app 02-focus.txt
app 07-new-features.txt
app 03-astro.txt
app 04-bulb-interval.txt 300
cli 05-movie 05-movie.txt

# --- 3. hands: aspect dial and the cable
if ask "Turn the ASPECT dial to C."; then cli 08-aspect-C 08-aspect.txt; fi
if ask "Turn the ASPECT dial back to where it was."; then cli 08-aspect-back 08-aspect.txt; fi
if (( HANDS )); then
  print "\n>>> When the FujiUSB window opens, pull the USB cable, wait five seconds, plug it back."
  app 09-reconnect.txt 120
fi
