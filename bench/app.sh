#!/bin/bash
# Smoke test of moonwalk.app: dry-run, scripted model, own settings and support directory. It shows the island and the
# overlay and presses the app's hotkeys, so it holds the screen lock, waits for 60 s without user input and stops on it.
# usage: client/build-app.sh && bench/app.sh
R=$(cd "$(dirname "$0")/.." && pwd); W=${MOONWALK_BENCH_DIR:-/tmp/mw}; D=$W/app; mkdir -p $D; rm -f $D/*.log $D/*.png $D/in
APP=$R/client/dist/moonwalk.app; C=$D/client.log; ID=local.moonwalk.app; FAILS=0; PID=
log() { echo "$(date +%H:%M:%S) $*" | tee -a $D/driver.log; }
now() { python3 -c 'import time; print(time.time())'; }
check() { if eval "$2"; then log "PASS $1"; else log "FAIL $1"; FAILS=$((FAILS+1)); fi; }
front() { $W/hit | sed -n 's/^frontmost: //p'; }
# Real key events go to whatever app is in front, so only send them while that is the test's own.
keys() { case "$(front)" in Calculator|moonwalk) $W/keys "$@";; *) log "STOP: $(front) came to the front, the user is back"; exit 1;; esac; }
idle() { ioreg -c IOHIDSystem | awk '/HIDIdleTime/ {printf "%d", $NF/1e9; exit}'; }
until_() { for _ in $(seq $(($1*20))); do eval "$2" && return 0; sleep 0.05; done; return 1; }
finish() {
  exec 3>&- 2>/dev/null
  [ -n "$PID" ] && kill -TERM $PID 2>/dev/null && until_ 6 '! kill -0 $PID 2>/dev/null' || kill -KILL $PID 2>/dev/null
  [ -n "$HAD" ] || defaults delete $ID 2>/dev/null
  rmdir $W/screen.lock
}
HAD=$(defaults read $ID 2>/dev/null | tr -d '{} \n')  # "{}" is what an earlier run left
[ -z "$HAD" ] || { echo "$ID has settings of the user, not touching them"; exit 1; }
until mkdir $W/screen.lock 2>/dev/null; do sleep 1; done
trap finish EXIT
log "screen lock taken"
until [ "$(idle)" -ge 60 ]; do sleep 2; done
open -a Calculator; sleep 1.5
mkfifo $D/in
t0=$(now)
MOONWALK_DRY_RUN=1 MOONWALK_MODEL=scripted MOONWALK_SUPPORT_DIR=$D/support $APP/Contents/MacOS/moonwalk < $D/in > $C 2>&1 &
PID=$!; exec 3>$D/in
# Nobody talks in this test: at the first sign of recording the app is killed.
(while kill -0 $PID 2>/dev/null; do [ "$($W/micuse $PID)" = ON ] && { kill -KILL $PID; echo "MIC OPENED, app killed" >> $D/driver.log; }; sleep 0.05; done) &
until_ 5 "$W/wins moonwalk | grep -q 'layer 3'"; log "island on screen after $(python3 -c "print(round($(now)-$t0,2))") s"
until_ 180 "grep -q 'data channel events open' $C"; check "session open after $(python3 -c "print(round($(now)-$t0,2))") s" "grep -q 'data channel events open' $C"
sleep 1
check "microphone closed" '[ "$($W/micuse $PID)" = off ]'
kill -0 $PID 2>/dev/null || exit 1
check "video leaves out the app's floating parts" "grep -q 'without this app.s floating parts' $C"
check "overlay does not take the AX hit test" "! $W/hit 900 500 | head -1 | grep -q moonwalk"
$W/ui $PID > $D/setup.txt; check "setup opens on the first launch" "grep -q 'Choose your agent' $D/setup.txt"
set=$($W/wins moonwalk | awk '$4=="0"{print $1; exit}'); screencapture -x -o -l $set $D/setup.png
[ "$(idle)" -ge 5 ] || { log "user is active, stopping"; exit 1; }
keys combo cmd+shift+j; sleep 0.6
$W/ui $PID > $D/composer.txt; check "cmd+shift+J opens the text field" "grep -q 'AXText[FA]' $D/composer.txt"
check "the text field has the keyboard" "grep 'AXText[FA]' $D/composer.txt | grep -q focused"
$W/ui $PID type "send hello"
until_ 5 "grep -q safety.started $C"; sleep 0.5
$W/ui $PID > $D/confirm.txt; check "confirmation in the island" "grep -q Allow $D/confirm.txt && grep -q 'type \"send hello\"' $D/confirm.txt"
win=$($W/wins moonwalk | awk '$4=="3"{print $1; exit}'); screencapture -x -o -l $win $D/confirm.png
check "focus goes back to Calculator after sending" '[ "$(front)" = Calculator ]'
$W/ui $PID press Allow; until_ 5 "grep -q '^agent: ' $C"
check "Allow runs the command" "grep -q 'safety.decision' $C && grep -q 'not executing c3: type' $C && grep -q '^agent: done' $C"
screencapture -x -o -l $win $D/reply.png
$W/ui $PID press "Set Up Later"; sleep 0.5; check "setup is not shown again" '[ "$(defaults read $ID onboarded)" = 1 ]'
echo "delete it" >&3; until_ 5 "[ \$(grep -c safety.started $C) -ge 2 ]"; sleep 0.3
keys combo escape; until_ 3 "grep -q user.takeover $C"; check "Escape stops during the confirmation" "grep -q 'takeover trigger: escape' $C && ! grep -q 'type(\"delete it\")' $C"
srv=$(pgrep -P $PID -f server.py); kill -KILL $srv; t1=$(now)
until_ 40 "[ \$(grep -c 'data channel events open' $C) -ge 2 ]"; check "reconnected $(python3 -c "print(round($(now)-$t1,2))") s after the server was killed" "[ \$(grep -c 'data channel events open' $C) -ge 2 ]"
srv=$(pgrep -P $PID -f server.py); cpu=$(top -l 2 -s 4 -pid $PID -stats cpu | tail -1); log "app cpu $cpu %, rss $(($(ps -o rss= -p $PID)/1024)) MB"
kill -KILL $PID; until_ 4 "! kill -0 $srv 2>/dev/null"; check "server ends when the app is killed" "! kill -0 $srv 2>/dev/null"
check "microphone never opened" "! grep -q 'MIC OPENED' $D/driver.log"
log "$FAILS failures"; exit $FAILS
