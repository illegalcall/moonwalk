#!/bin/bash
# Runs a command holding $W/screen.lock (owner: $AO_SESSION_ID). The lock is taken only once there has been no user
# input for $IDLE_S (default 60) s, and given back if input comes before the command starts. A playing video counts
# as the user being there: it holds a "Video Wake Lock" power assertion.
# usage: bench/lock.sh CMD [ARG...]
W=${MOONWALK_BENCH_DIR:-/tmp/mw}; L=$W/screen.lock; IDLE_S=${IDLE_S:-60}
idle() {
  pmset -g assertions | grep -q 'named: "Video Wake Lock"' && { echo 0; return; }
  ioreg -c IOHIDSystem | awk '/HIDIdleTime/ {printf "%d", $NF/1e9; exit}'
}
release() { rm -f $L/owner; rmdir $L 2>/dev/null; }
while :; do
  until [ "$(idle)" -ge $IDLE_S ] && mkdir $L 2>/dev/null; do sleep 5; done
  # Only now is the lock ours, so only now may an exit remove it.
  trap release EXIT; trap 'exit 1' INT TERM
  echo "${AO_SESSION_ID:-pid $$}" > $L/owner
  [ "$(idle)" -ge $IDLE_S ] && break
  release; trap - EXIT INT TERM  # the user came back while the lock was being taken
done
echo "$(date +%H:%M:%S) screen lock taken after $(idle) s without user input"
"$@" & c=$!
trap 'kill $c 2>/dev/null; wait $c; exit 1' INT TERM
wait $c
