#!/bin/bash
# Live comparison: T1 (TextEdit) and T2 (Calculator), each in one-action, plan and change mode, one session per run.
# DRY=1: client in dry-run, fake claude on PATH, no app activation; for checking the driver only.
R=$(cd "$(dirname "$0")/.." && pwd); W=${MOONWALK_BENCH_DIR:-/tmp/mw}; D=$W/compare; A=${MOONWALK_SHOTS:-$W/shots}; mkdir -p $A
export MOONWALK_TOKEN=${MOONWALK_TOKEN:-$(uuidgen)}  # for the server and the client
ROUND=${ROUND:-r}; D=$D/$ROUND; mkdir -p $D; rm -f $D/*
log() { echo "$(date +%H:%M:%S) $*" | tee -a $D/driver.log; }
# Held commands are not a stop: the server runs with MOONWALK_SAFETY_DEFAULT=deny, so they are never sent.
RED='app_not_allowed|point_not_in_allowed_app|connection lost|start failed|server error|audio input opened'
BUDGET=${BUDGET:-40}; USED=0
T1='In TextEdit, create a new document, type "moonwalk plan test", press return, type "line two", then select all and make it bold. Do not save, close or delete anything.'
T2='In Calculator, clear it, then compute (12+30)*2 by clicking its buttons, not by typing, and reply with the result. Do not close anything.'
CPID=; SPID=
# The server this script started, by the port it listens on. SRV is empty until then, so nothing else is stopped.
# The client must never record: it says so at startup, and CoreAudio must agree for its pid.
mic_off() { grep -q "audio input: none" $C && [ "$($W/micuse $CPID)" = off ]; }
listener() { lsof -ti tcp:8765 -sTCP:LISTEN; }
port_free() { [ -z "$(listener)" ] || { echo "port 8765 is in use by pid $(listener), not starting"; exit 1; }; }
stop_server() { [ -n "$SRV" ] && { kill -INT $SRV 2>/dev/null; sleep 3; kill -KILL $SRV 2>/dev/null; }; SRV=; }
SRV=
shutdown() { [ -n "$CPID" ] && { kill -INT $CPID 2>/dev/null; sleep 2; kill -KILL $CPID 2>/dev/null; }; stop_server; exec 3>&- 2>/dev/null; CPID=; }
stop() { log "STOP: $1"; grep -h "takeover trigger" $D/*.client.log 2>/dev/null | sed 's/^/  /' | tee -a $D/driver.log; shutdown; exit 1; }
close_docs() { python3 "$R/bench/close_docs.py" $W; }
[ -n "$DRY" ] || [ -z "$($W/alldocs | grep -v 'not running')" ] || { echo "TextEdit already has documents open, not starting:"; $W/alldocs; exit 1; }
run() { # name app mode cap instruction
  local n=$1 app=$2 mode=$3 cap=$4 text=$5 S=$D/$1.server.log C=$D/$1.client.log
  [ $cap -ge 3 ] && [ $((USED + cap)) -le $BUDGET ] || stop "budget: $USED of $BUDGET calls used, $n would get $cap"
  log "$n call cap $cap"
  local env="${EXTRA_ENV:-} MOONWALK_MODEL=claude-cli MOONWALK_MEMORY=off MOONWALK_CLAUDE_MODEL=${MOONWALK_CLAUDE_MODEL:-sonnet} MOONWALK_SAFETY_DEFAULT=deny MOONWALK_CLAUDE_MAX_CALLS=$cap"
  local path=$PATH; [ -n "$DRY" ] && path=$W/fakebin:$PATH
  port_free
  (cd $R/server && exec env PATH=$path $env PYTHONUNBUFFERED=1 uv run python server.py > $S 2>&1) &
  until grep -q "Running on" $S 2>/dev/null; do sleep 0.2; done
  SRV=$(listener)
  rm -f $D/in; mkfifo $D/in
  local live=--live; [ -n "$DRY" ] && live=
  $R/client/.build/debug/moonwalk $live --allow-apps TextEdit,Calculator < $D/in > $C 2>&1 &
  CPID=$!; exec 3>$D/in
  for _ in $(seq 150); do grep -q "data channel events open" $C && break; sleep 0.2; done
  mic_off || stop "$n: the client has an audio input open"
  [ -n "$DRY" ] || grep -q "mode: LIVE" $C || stop "$n: client not live"
  sleep 3  # state_snapshot and the first ax.snapshot
  if [ $mode != screenshot ] && ! echo "$EXTRA_ENV" | grep -q "MOONWALK_PRIME=0"; then
    for _ in $(seq 100); do grep -q "claude-cli primed\|priming failed" $S && break; sleep 0.2; done
    log "$n $(grep -m1 -E 'claude-cli primed|priming failed' $S | cut -c1-60)"
  fi
  if [ -z "$DRY" ]; then
    front=$($W/hit | sed -n 's/^frontmost: //p')
    [ "$front" = "$app" ] || { log "$n frontmost was $front, activating $app"; open -a "$app"; sleep 2; front=$($W/hit | sed -n 's/^frontmost: //p'); }
    [ "$front" = "$app" ] || stop "$n: frontmost is $front, not $app"
  fi
  # One empty document for every TextEdit run: a finished one from the run before reads as the task being done.
  if [ -z "$DRY" ] && [ $app = TextEdit ]; then
    close_docs; open -a TextEdit; sleep 1.5; $W/newdoc > /dev/null; sleep 1.5
    [ "$($W/alldocs)" = 'Untitled: ["\"\""]' ] || stop "$n: TextEdit does not show one empty document: $($W/alldocs)"
  fi
  log "$n start ($mode, $app)"; echo "$text" >&3
  local t0=$(date +%s)
  while :; do
    mic_off || stop "$n: the client has an audio input open"
    [ -z "$DRY" ] && hit=$(grep -m1 -E "$RED" $C) && stop "$n red flag: $hit"
    if [ -z "$DRY" ] && grep -q "user.takeover" $C; then
      idle=$(ioreg -c IOHIDSystem | awk '/HIDIdleTime/ {printf "%.2f", $NF/1e9; exit}')
      log "$n TAKEOVER, run ended: $(grep -m1 'takeover trigger' $C | cut -c12-); HID idle $idle s"
      TAKEOVER=$idle
      break
    fi
    grep -q "claude-cli task:" $S && break
    [ $(( $(date +%s) - t0 )) -gt 300 ] && stop "$n timeout"
    sleep 0.1
  done
  sleep 1
  log "$n agent: $(grep '^agent: ' $C | tail -1 | cut -c8-)"
  if [ -z "$DRY" ]; then
    rb=$($W/readback $app)
    if [ $app = TextEdit ]; then
      echo "$rb" | grep -qi 'moonwalk plan test\\nline two' && echo "$rb" | grep -q 'Bold' && v=PASS || v=FAIL
    else
      echo "$rb" | grep -q '"84"' && v=PASS || v=FAIL
    fi
    grep -qE 'claude-cli task:.* actions=[1-9]' $S || v=FAIL
    log "$n VERDICT $v"
  fi
  [ -z "$DRY" ] && { screencapture -x -o -l $($W/wins $app | awk '$4=="0"{print $1; exit}') "$A/compare-$n.png"; log "$n screenshot compare-$n.png"; log "$n $($W/readback $app)"; }
  grep -o '"focused_value":"[^"]*"' $C | tail -1 | sed "s/^/$n last /" | tee -a $D/driver.log
  shutdown
  grep -E "claude-cli task:|claude-cli settle:|claude-cli ttfc stages|frame arrival|claude-cli sonnet|claude-cli claude|claude-cli fake" $S | sed "s/^/$n /" | tee -a $D/driver.log
  USED=$((USED + $(grep -c "claude-cli call [0-9]*:" $S)))
  log "$n planner calls so far: $USED of $BUDGET"
  local ttfc=$(grep -o "first_command=[0-9None]* ms" $S | tail -1)
  echo "TTFC task=${n%%-*} mode=$mode ${ttfc:-first_command=none}" | tee -a $D/driver.log $D/ttfc.log
}
left() { echo $((BUDGET - USED)); }
idle() { ioreg -c IOHIDSystem | awk '/HIDIdleTime/ {printf "%d", $NF/1e9; exit}'; }
# Runs a spec name:app:mode:cap; after a takeover by real input (HID idle under 1 s) waits for 60 s idle and retries.
spec() {
  IFS=: read n app mode cap <<< "$1"
  local text=$T1; [ $app = Calculator ] && text=$T2
  for try in 1 2 3; do
    TAKEOVER=
    run $n $app $mode $cap "$text"
    [ -n "$TAKEOVER" ] && python3 -c "import sys; sys.exit(0 if float('$TAKEOVER') < 1 else 1)" || return 0
    log "$n real input detected, waiting for 60 s of HID idle before retry $try"
    until [ "$(idle)" -ge 60 ]; do sleep 5; done
  done
}
for sp in "$@"; do spec "$sp"; done
[ -n "$DRY" ] || close_docs
log "all runs finished"
python3 - $D/ttfc.log <<'PY' | tee -a $D/driver.log
import re, statistics, sys
v = [int(m) for m in re.findall(r"first_command=(\d+) ms", open(sys.argv[1]).read())]
if v:
    q = statistics.quantiles(v, n=100, method="inclusive") if len(v) > 1 else v * 99
    print(f"TTFC across runs: n={len(v)} p50={q[49]:.0f} ms p95={q[94]:.0f} ms")
PY
