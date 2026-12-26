#!/bin/bash
# Voice-path runs: MOONWALK_STT=1, speech injected by inject_speech.py, live client in the guard.
# usage: ROUND=v1 voice.sh name:app:cap ...
R=$(cd "$(dirname "$0")/.." && pwd); W=${MOONWALK_BENCH_DIR:-/tmp/mw}; A=${MOONWALK_SHOTS:-$W/shots}; mkdir -p $A
export MOONWALK_TOKEN=${MOONWALK_TOKEN:-$(uuidgen)}  # for the server and the client
D=$W/voice/${ROUND:-v}; mkdir -p $D; rm -f $D/*
log() { echo "$(date +%H:%M:%S) $*" | tee -a $D/driver.log; }
RED='app_not_allowed|point_not_in_allowed_app|computer\.safety\.started|connection lost|start failed|server error|audio input opened'
CPID=
# The server this script started, by the port it listens on. SRV is empty until then, so nothing else is stopped.
# The client must never record: it says so at startup, and CoreAudio must agree for its pid.
mic_off() { grep -q "audio input: none" $C && [ "$($W/micuse $CPID)" = off ]; }
listener() { lsof -ti tcp:8765 -sTCP:LISTEN; }
port_free() { [ -z "$(listener)" ] || { echo "port 8765 is in use by pid $(listener), not starting"; exit 1; }; }
stop_server() { [ -n "$SRV" ] && { kill -INT $SRV 2>/dev/null; sleep 3; kill -KILL $SRV 2>/dev/null; }; SRV=; }
SRV=
shutdown() { [ -n "$CPID" ] && { kill -INT $CPID 2>/dev/null; sleep 2; kill -KILL $CPID 2>/dev/null; }; [ -n "$IPID" ] && kill $IPID 2>/dev/null; IPID=; stop_server; exec 3>&- 2>/dev/null; CPID=; }
stop() { log "STOP: $1"; shutdown; exit 1; }
run() {
  IFS=: read n app cap <<< "$1"
  local S=$D/$n.server.log C=$D/$n.client.log I=$D/$n.inject.log
  local path=$PATH live=--live; [ -n "$DRY" ] && { path=$W/fakebin:$PATH; live=; }
  port_free
  (cd $R/server && exec env PATH=$path ${EXTRA_ENV:-} MOONWALK_MODEL=claude-cli MOONWALK_MEMORY=off MOONWALK_CLAUDE_MODEL=${MOONWALK_CLAUDE_MODEL:-sonnet} MOONWALK_SAFETY_DEFAULT=deny \
     MOONWALK_CLAUDE_MAX_CALLS=$cap MOONWALK_STT=1 MOONWALK_TEST_JOIN=1 PYTHONUNBUFFERED=1 \
     uv run python server.py > $S 2>&1) &
  for _ in $(seq 300); do grep -q "Running on" $S 2>/dev/null && break; sleep 0.2; done
  grep -q "Running on" $S || stop "$n: server did not start"
  SRV=$(listener)
  rm -f $D/in; mkfifo $D/in
  $R/client/.build/debug/moonwalk $live --allow-apps TextEdit,Calculator < $D/in > $C 2>&1 &
  CPID=$!; exec 3>$D/in
  for _ in $(seq 150); do grep -q "data channel events open" $C && break; sleep 0.2; done
  mic_off || stop "$n: the client has an audio input open"
  sleep 3
  front=$($W/hit | sed -n 's/^frontmost: //p'); [ -n "$DRY" ] && front=$app
  [ "$front" = "$app" ] || { log "$n frontmost was $front, activating $app"; open -a "$app"; sleep 2; front=$($W/hit | sed -n 's/^frontmost: //p'); }
  [ "$front" = "$app" ] || stop "$n: frontmost is $front, not $app"
  for _ in $(seq 100); do grep -q "claude-cli primed\|priming failed" $S && break; sleep 0.2; done
  log "$n $(grep -m1 -E 'claude-cli primed|priming failed' $S | cut -c1-60)"
  sid=$(sed -n 's/^\[moonwalk\] session \([0-9a-f]*\)$/\1/p' $C | head -1)
  log "$n start: speaking ${n%%-*}.wav into session $sid"
  (cd $R/server && exec uv run python ../bench/inject_speech.py $sid $W/voice/${n%%-*}.wav 30 > $I 2>&1) & IPID=$!
  local t0=$(date +%s)
  while :; do
    mic_off || stop "$n: the client has an audio input open"
    [ -z "$DRY" ] && hit=$(grep -m1 -E "$RED" $C) && stop "$n red flag: $hit"
    if grep -q "user.takeover" $C; then
      log "$n TAKEOVER: $(grep -m1 'takeover trigger' $C | cut -c12-); HID idle $(ioreg -c IOHIDSystem | awk '/HIDIdleTime/ {printf "%.2f s", $NF/1e9; exit}')"
      break
    fi
    grep -q "^agent: " $C && grep -q "voice final" $S && break
    [ -n "$DRY" ] && grep -q "voice final" $S && [ $(( $(date +%s) - t0 )) -gt 25 ] && break
    [ $(( $(date +%s) - t0 )) -gt 150 ] && { log "$n timeout"; break; }
    sleep 0.1
  done
  sleep 2
  log "$n agent: $(grep '^agent: ' $C | tail -1 | cut -c8-)"
  rb=$($W/readback $app); [ -n "$DRY" ] && rb=dry; log "$n $rb"
  if [ $app = TextEdit ]; then echo "$rb" | grep -qiE 'moonwalk plan test\\nline (two|2)' && echo "$rb" | grep -q Bold && v=PASS || v=FAIL
  else echo "$rb" | grep -q '"84"' && v=PASS || v=FAIL; fi
  log "$n VERDICT $v"
  [ -n "$DRY" ] || screencapture -x -o -l $($W/wins $app | awk '$4=="0"{print $1; exit}') "$A/voice-$ROUND-$n.png"
  shutdown
  grep -E "claude-cli task:|claude-cli settle:|frame arrival|claude-cli claude" $S | sed "s/^/$n /" | tee -a $D/driver.log
  python3 "$R/bench/timeline.py" $I $S | sed "s/^/$n /" | tee -a $D/driver.log
}
for sp in "$@"; do run "$sp"; done
log "all runs finished"
