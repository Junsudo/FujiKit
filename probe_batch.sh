#!/bin/bash
# 설정 하나를 여러 값으로 바꿔가며 촬영하고, 지정한 exif 태그를 읽는다.
# 사용법: ./probe_batch.sh 0xD030 ColorChromeFXBlue 1 2 3
APP=/Users/junsu/FujiKit/FujiKit.app
LOG=/Users/junsu/FujiKit/s.log
RAF=/Users/junsu/FujiKit/p.raf
code=$1; tags=$2; shift 2
for v in "$@"; do
  rm -f "$LOG" "$RAF"
  open "$APP" --env FUJI_LOG="$LOG" --args usb-setcap --code "$code" --value "$v" --out "$RAF" --browse 25 >/dev/null 2>&1
  for _ in $(seq 1 30); do
    grep -qE 'captured|failed|no USB' "$LOG" 2>/dev/null && break
    pgrep -f fujikit >/dev/null || break
    sleep 3
  done
  sleep 1
  if [ -f "$RAF" ]; then
    out=$(exiftool -s -s -s $(for t in ${tags//,/ }; do printf ' -%s' "$t"; done) "$RAF" 2>/dev/null | tr '\n' '/' | sed 's|/$||')
    echo "  $v → ${out:-(태그없음)}"
  else
    echo "  $v → (촬영실패: $(grep -oE 'failed.*|no USB.*' "$LOG" 2>/dev/null | head -1))"
  fi
done
