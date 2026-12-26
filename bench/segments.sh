#!/bin/bash
# Runs suite.sh with PAUSE=1 until every task has run: each segment holds the screen lock, starts after $IDLE_S
# (default 300) s without user input and is round ROUND.N. usage: ROUND=b3 [SUITE=...] bench/segments.sh typed|voice
B=$(dirname "$0"); W=${MOONWALK_BENCH_DIR:-/tmp/mw}; export DONE_FILE=$W/suite/$ROUND.done PAUSE=1 IDLE_S=${IDLE_S:-300}
mkdir -p $W/suite; rm -f $DONE_FILE
for n in $(seq 20); do
  ROUND=$ROUND.$n $B/lock.sh $B/suite.sh "$@"; rc=$?
  [ $rc = 3 ] || exit $rc
  echo "$(date +%H:%M:%S) segment $n paused by user input"
done
