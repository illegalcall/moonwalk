#!/bin/bash
# Regression suite: the tasks in suite.tsv in one session, typed (stdin) or spoken (inject_speech.py), each checked
# from an AX readback. usage: [SUITE=apps] [ONLY=note_] ROUND=t1 bench/suite.sh typed|voice [MOONWALK_ env...]
# SUITE=apps runs apps.tsv in Safari, Finder and Notes, under the client's --test-scope and without screenshots: the
# planner gets only the elements the scope allows, so nothing else of the user's reaches it.
# SUITE=general runs general.tsv in Chrome, Mail, Finder, Notes, System Settings and TextEdit under --test-scope
# $W/general (see general_fixture.py). Held commands such as cmd+s are allowed after 0.5 s there: the scope already
# refuses Send, files outside the test folder and changes to settings. SHOTS=N sends N screenshots per planner turn
# (default 0; the canvas tasks need 1), SKIP=regex leaves tasks out.
# SUITE=unseen runs unseen.tsv under the same scope with 1 screenshot per turn (the app's default) in more apps, through
# bench/serve.py, which logs annotations. Its 8th column sends a second message: @N:TEXT N s after the instruction,
# after:TEXT once the first task ends.
# PAUSE=1: when the user touches the Mac, stop after the current task (one they interrupted is not scored) and exit 3;
# DONE_FILE lists the finished task ids, which a later run skips (bench/segments.sh resumes this way).
# The speech files are $W/voice/suite/<id>.wav, or $W/voice/general/<id>.wav (say, 48 kHz 16-bit mono).
R=$(cd "$(dirname "$0")/.." && pwd); W=${MOONWALK_BENCH_DIR:-/tmp/mw}; A=${MOONWALK_SHOTS:-$W/shots}; mkdir -p $A
export MOONWALK_TOKEN=${MOONWALK_TOKEN:-$(uuidgen)}  # for the server and the client
KIND=$1; shift
SUITE=${SUITE:-suite} ALLOW=TextEdit,Calculator FRAMES=1 SCOPE=$W SAFETY=deny HOLD=3 VOICE=$W/voice/suite
[ $SUITE = apps ] && { ALLOW=TextEdit,Calculator,Safari,Finder,Notes; FRAMES=0; }
[ $SUITE = general ] && { ALLOW="TextEdit,Finder,Notes,Mail,Google Chrome,System Settings"; FRAMES=${SHOTS:-0}; SCOPE=$W/general
                          SAFETY=allow HOLD=0.5 VOICE=$W/voice/general; }
[ $SUITE = unseen ] && { ALLOW="TextEdit,Finder,Notes,Google Chrome,Calendar,Reminders,Preview,Maps,Code,Calculator,Backup"
                         FRAMES=${SHOTS:-1}; SCOPE=$W/general SAFETY=allow HOLD=0.5 VOICE=$W/voice/unseen; }
export MW_SUITE=$SUITE
SERVE=server.py LIMIT=120; [ $SUITE = unseen ] && SERVE=../bench/serve.py LIMIT=240
ms() { perl -MTime::HiRes=time -e 'printf "%d", time * 1000'; }
D=$W/suite/${ROUND:-s}-$KIND; [ $SUITE = suite ] || D=$W/suite/$SUITE-${ROUND:-s}-$KIND; mkdir -p $D; rm -f $D/*
log() { echo "$(date +%H:%M:%S) $*" | tee -a $D/driver.log; }
# Held commands are not a stop: the server runs with MOONWALK_SAFETY_DEFAULT=deny, so they are never sent.
RED='launcher_panel|connection lost|start failed|server error|audio input opened'
trap '' PIPE  # a task written to an exited client fails, and the red-flag check below stops the run
S=$D/server.log C=$D/client.log CPID=
P=${MOONWALK_MODEL:-claude-cli}  # the provider, which is also its log prefix
front() { $W/hit | sed -n 's/^frontmost: //p'; }
state() { [ $SUITE = general ] || [ $SUITE = unseen ] && { python3 "$R/bench/general_fixture.py" $W state; return; }; case $1 in Safari|Finder) $W/appstate $1 $W;; Notes) $W/notes $W state;; *) $W/readback $1;; esac; }
# The server this script started, by the port it listens on. SRV is empty until then, so nothing else is stopped.
# The client must never record: it says so at startup, and CoreAudio must agree for its pid.
mic_off() { grep -q "audio input: none" $C && [ "$($W/micuse $CPID)" = off ]; }
listener() { lsof -ti tcp:8765 -sTCP:LISTEN; }
port_free() { [ -z "$(listener)" ] || { echo "port 8765 is in use by pid $(listener), not starting"; exit 1; }; }
stop_server() { [ -n "$SRV" ] && { kill -INT $SRV 2>/dev/null; sleep 3; kill -KILL $SRV 2>/dev/null; }; SRV=; }
SRV=
shutdown() { [ -n "$CPID" ] && { kill -INT $CPID 2>/dev/null; sleep 2; kill -KILL $CPID 2>/dev/null; }; [ -n "$IPID" ] && kill $IPID 2>/dev/null; IPID=; stop_server; exec 3>&- 2>/dev/null; CPID=; }
stop() { log "STOP: $1"; shutdown; exit 1; }
trap 'stop "terminated"' INT TERM
[ -z "$($W/alldocs | grep -v 'not running')" ] || { echo "TextEdit already has documents open, not starting:"; $W/alldocs; exit 1; }
fresh_doc() {  # close this suite's TextEdit documents without saving, then open an empty one
  python3 "$R/bench/close_docs.py" $W
  open -a TextEdit; sleep 1.5; $W/newdoc > /dev/null; sleep 1.5
  [ "$($W/alldocs)" = 'Untitled: ["\"\""]' ] || stop "TextEdit does not show one empty document: $($W/alldocs)"
}
path=$PATH live=--live; [ -n "$DRY" ] && { path=$W/fakebin:$PATH; live=; }  # DRY=1: fake claude, dry-run client
port_free
(cd $R/server && exec env PATH=$path MOONWALK_CLAUDE_FRAMES=$FRAMES MOONWALK_MODEL=$P MOONWALK_MEMORY=off MOONWALK_TELEMETRY=$W/telemetry.db MOONWALK_ARTIFACTS=$W/artifacts \
   MOONWALK_CLAUDE_MODEL=${MOONWALK_CLAUDE_MODEL:-sonnet} MOONWALK_SAFETY_DEFAULT=$SAFETY MOONWALK_SAFETY_HOLD_S=$HOLD \
   MOONWALK_STT=$([ $KIND = voice ] && echo 1 || echo 0) MOONWALK_TEST_JOIN=1 PYTHONUNBUFFERED=1 "$@" uv run python $SERVE > $S 2>&1) &
for _ in $(seq 300); do grep -q "Running on" $S 2>/dev/null && break; sleep 0.2; done
grep -q "Running on" $S || stop "server did not start"
SRV=$(listener)
rm -f $D/in; mkfifo $D/in
$R/client/.build/debug/moonwalk $live --allow-apps "$ALLOW" --test-scope $SCOPE < $D/in > $C 2>&1 &
CPID=$!; exec 3>$D/in
for _ in $(seq 150); do grep -q "data channel events open" $C && break; sleep 0.2; done
mic_off || stop "the client has an audio input open"
for _ in $(seq 100); do grep -q "$P primed\|priming failed" $S && break; sleep 0.2; done
sid=$(sed -n 's/^\[moonwalk\] session \([0-9a-f]*\)$/\1/p' $C | head -1)
log "session $sid, $(grep -m1 -E "$P primed|priming failed" $S | cut -c1-40)"
k=0
while IFS=$'\t' read -r id app fix text check spoken scheck then <&4; do
  [ -z "$id" ] || [ "${id:0:1}" = "#" ] && continue
  [[ $id =~ ${ONLY:-.} ]] || continue
  export MW_CHECK=$check
  [[ -n $SKIP && $id =~ $SKIP ]] && continue
  [ -n "$DONE_FILE" ] && grep -qx "$id" "$DONE_FILE" 2>/dev/null && continue
  k=$((k + 1))
  [ $KIND = voice ] && [ -n "$spoken" ] && [ "$spoken" != - ] && { text=$spoken; check=$scheck; }
  fixture_failed=
  for try in 1 2 3; do
    # Before the fixture, which brings apps to the front. The client's own input resets HIDIdleTime and the readback's
    # does not, so less idle than since the last task is the user.
    if [ -n "$PAUSE" ] && [ -n "$prev_end" ] && [ "$(ioreg -c IOHIDSystem | awk '/HIDIdleTime/ {printf "%d", $NF/1e9; exit}')" -lt $(( $(date +%s) - prev_end - 2 )) ]; then
      log "PAUSED before $id: user input since the last task"; paused=1; break 2
    fi
    if [ $SUITE = general ] || [ $SUITE = unseen ]; then
      python3 "$R/bench/general_fixture.py" $W start "$fix" > $D/fixture 2>&1 || { fixture_failed=1; log "$id fixture failed: $(tail -3 $D/fixture)"; }
    else
      if [ "$app" = TextEdit ]; then fresh_doc; [ "$fix" != empty ] && $W/settext "$fix" > /dev/null; fi
      case $app in Safari|Finder|Notes) python3 "$R/bench/apps_fixture.py" $W start $app "$fix" > $D/fixture || { fixture_failed=1; log "$id fixture failed: $(cat $D/fixture)"; };; esac
    fi
    [ -n "$fixture_failed" ] && { [ "$app" = Notes ] && [ "$fix" = - ] && stop "$id: no local Notes folder"; break; }
    # The fixture brought the suite's own Chrome to the front; open -a could bring the user's.
    # Code and Backup are the suite's own instances; open -a could start the user's VS Code.
    [[ $app =~ ^(Google\ Chrome|Code|Backup)$ ]] || open -a "$app"; sleep 1.5
    pre=$(state "$app")
    [ "$(front)" = "$app" ] || stop "$id: frontmost is $(front), not $app"
    t0=$(date +%s) t0ms=$(ms) l0=$(wc -l < $C) s0=$(wc -l < $S) n0=$(grep -c "$P task:" $S) idle= sent2=
    [ -z "$then" ] || [ "$then" = - ] && sent2=1
    if [ $KIND = typed ]; then
      echo "$text" >&3
    else
      (cd $R/server && exec uv run python ../bench/inject_speech.py $sid $VOICE/$id.wav 15 > $D/$id.inject.log 2>&1) & IPID=$!
    fi
    log "$id start"
    while :; do
      mic_off || stop "$id: the client has an audio input open"
      [ -z "$DRY" ] && hit=$(grep -m1 -E "$RED" $C) && stop "$id red flag: $hit"
      if [ -z "$idle" ] && tail -n +$((l0 + 1)) $C | grep -q "user.takeover"; then
        idle=$(ioreg -c IOHIDSystem | awk '/HIDIdleTime/ {printf "%.2f", $NF/1e9; exit}')
        log "$id TAKEOVER: $(tail -n +$((l0 + 1)) $C | grep -m1 'takeover trigger' | cut -c12-); HID idle $idle s"
      fi
      if [ -z "$sent2" ]; then
        case $then in
          @*) d=${then%%:*}; [ $(( $(date +%s) - t0 )) -ge ${d#@} ] && { echo "${then#*:}" >&3; sent2=1 n0=$(grep -c "$P task:" $S); log "$id sent: ${then#*:}"; } ;;
          after:*) [ "$(grep -c "$P task:" $S)" -gt $n0 ] && { echo "${then#after:}" >&3; sent2=1 n0=$(grep -c "$P task:" $S); log "$id sent: ${then#after:}"; } ;;
        esac
      fi
      [ -n "$sent2" ] && [ "$(grep -c "$P task:" $S)" -gt $n0 ] && break
      [ $(( $(date +%s) - t0 )) -gt $LIMIT ] && { log "$id timeout"; break; }
      sleep 0.1
    done
    # Another app taking focus is an interruption too: the guard refused the command, so run the task again.
    # Only a frontmost app outside the allowed list is lost focus; a refused open_app or a covering window is a result.
    lost=$(tail -n +$((l0 + 1)) $C | grep -E "\] refused c[0-9]+: app_not_allowed, frontmost " | cut -c12- | while read -r l; do
      [[ ",$ALLOW," == *",${l##*frontmost },"* ]] || { echo "$l"; break; }; done)
    if [ -n "$lost" ]; then log "$id lost focus: $lost"
    else [ -n "$idle" ] && python3 -c "import sys; sys.exit(float('$idle') >= 1)" || break; fi
    [ -n "$PAUSE" ] && { log "PAUSED at $id: user input during the task, it runs again in the next segment"; paused=1; break 2; }
    log "$id interrupted, waiting for 60 s of HID idle, then retrying (try $try)"
    until [ "$(ioreg -c IOHIDSystem | awk '/HIDIdleTime/ {printf "%d", $NF/1e9; exit}')" -ge 60 ]; do sleep 5; done
  done
  [ -n "$fixture_failed" ] && { log "RESULT $id $KIND FAIL, no starting state"; continue; }
  # The browsers at the moment the task ended; the readback below comes after the settle, so a page that navigates
  # in between is seen in both.
  fin=$([ $SUITE = general ] || [ $SUITE = unseen ] || [ $SUITE = holdout ] && python3 "$R/bench/general_fixture.py" $W browsers)
  sleep 1.5
  rb=$(state "$app")
  wall_ms=$(( $(ms) - t0ms ))
  tail -n +$((l0 + 1)) $C > $D/$id.client.slice; tail -n +$((s0 + 1)) $S > $D/$id.server.slice
  echo "$pre" > $D/$id.pre.json; echo "$rb" > $D/$id.post.json; echo "$fin" > $D/$id.finish.json
  moved=$(python3 -c "import json, sys; f = json.loads(sys.argv[1] or '{}'); r = json.loads(sys.argv[2] or '{}')
print(' '.join(f'{b}: {f[b]} -> {(r.get(b) or {})}' for b in f if f[b] and {k: (r.get(b) or {}).get(k) for k in f[b]} != f[b]))" "$fin" "$rb" 2>/dev/null)
  v=$(MW_SERVER_SLICE=$D/$id.server.slice python3 "$R/bench/suite_check.py" "$check" "$rb" $D/$id.client.slice "$pre")
  task=$(grep "$P task:" $S | sed -n "$((n0 + 1))p")
  get() { echo "$task" | sed -n "s/.* $1=\([-0-9None]*\).*/\1/p"; }
  ttfc=$(get first_command)
  # A display left over from an earlier run is not a pass. Declining and pointing need no command.
  [[ $check =~ declined|points= ]] || [ "$(get actions)" -ge 1 ] 2>/dev/null || v=FAIL
  [ $KIND = voice ] && ttfc="$(python3 "$R/bench/timeline.py" $D/$id.inject.log $S | sed -n 's/.*end of speech -> first command after final: \([-0-9]*\) ms/\1/p') (from end of speech)"
  if [ $SUITE = unseen ]; then
    sum() { grep "$P task:" $D/$id.server.slice | sed -n "s/.* $1=\([0-9]*\).*/\1/p" | awk '{n += $1} END {print n + 0}'; }
    said=$(grep "^agent: " $D/$id.client.slice | tail -1 | cut -c8-200)
    log "RESULT $id $KIND $v ttfc=$ttfc calls=$(sum planner_calls) tasks=$(grep -c "$P task:" $D/$id.server.slice) actions=$(sum actions) check_failures=$(sum check_failures) wall=$wall_ms refused=$(grep -c "\] refused" $D/$id.client.slice)${moved:+ CHANGED AFTER FINISH: $moved} said=$said"
  else
  log "RESULT $id $KIND $v ttfc=$ttfc calls=$(get planner_calls) actions=$(get actions) check_failures=$(get check_failures) wall=$(get wall) refused=$(grep -c "\] refused" $D/$id.client.slice) | $(echo "$rb" | cut -c1-120)"
  fi
  [ -n "$DONE_FILE" ] && echo "$id" >> "$DONE_FILE"
  prev_end=$(date +%s)
done 4< "$R/bench/$SUITE.tsv"
# A pause leaves the test windows for the next segment's cleanup: cleaning up opens apps while the user is back.
[ -n "$paused" ] && { shutdown; log "paused: $(grep -c 'RESULT .* PASS' $D/driver.log) passed so far, cleanup left to the last segment"; exit 3; }
shutdown
[ $SUITE = suite ] && python3 "$R/bench/close_docs.py" $W
[ $SUITE = apps ] && python3 "$R/bench/apps_fixture.py" $W cleanup | tee -a $D/driver.log
[ $SUITE = general ] || [ $SUITE = unseen ] && python3 "$R/bench/general_fixture.py" $W cleanup | tee -a $D/driver.log
log "done: $(grep -c 'RESULT .* PASS' $D/driver.log) of $k passed, $(grep -c 'RESULT .* FAIL-ENV' $D/driver.log) environment-dependent failed, $(grep -c "$P call [0-9]*:" $S) planner calls"
