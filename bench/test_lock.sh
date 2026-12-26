#!/bin/bash
# Checks bench/lock.sh with a fake ioreg and a temporary bench folder, without the screen: bash bench/test_lock.sh
B=$(cd "$(dirname "$0")" && pwd); T=$(mktemp -d); export MOONWALK_BENCH_DIR=$T IDLE_S=60 AO_SESSION_ID=tester
mkdir $T/bin; export PATH=$T/bin:$PATH
# The fake ioreg prints the next idle time (seconds) from $T/idle, one per call; the last line repeats.
cat > $T/bin/ioreg <<'EOF'
#!/bin/bash
f=$MOONWALK_BENCH_DIR/idle; v=$(head -1 $f); [ "$(wc -l < $f)" -gt 1 ] && sed -i '' 1d $f
echo "    | |   \"HIDIdleTime\" = ${v}000000000"
EOF
chmod +x $T/bin/ioreg
# The fake pmset prints $T/assertions, empty unless a test puts a playing video's assertion there.
printf '#!/bin/bash\ncat $MOONWALK_BENCH_DIR/assertions 2>/dev/null\n' > $T/bin/pmset; chmod +x $T/bin/pmset
fail() { echo "FAIL: $*"; exit 1; }
lock() { ls -d $T/screen.lock 2>/dev/null; }

# 1. The user is active: nothing is locked while waiting, and stopping the wait leaves no lock.
echo 10 > $T/idle
bash $B/lock.sh true & p=$!; sleep 2
[ -z "$(lock)" ] || fail "locked while the user is active"
kill $p; wait $p 2>/dev/null; [ -z "$(lock)" ] || fail "a lock was left"

# 2. Another owner holds the lock: waiting and stopping never removes theirs.
mkdir $T/screen.lock; echo other > $T/screen.lock/owner; echo 400 > $T/idle
bash $B/lock.sh true & p=$!; sleep 2; kill $p; wait $p 2>/dev/null
[ "$(cat $T/screen.lock/owner)" = other ] || fail "another owner's lock was removed"
rm -r $T/screen.lock

# 3. Idle long enough: the command runs holding the lock, which is gone afterwards.
echo 400 > $T/idle
out=$(bash $B/lock.sh cat $T/screen.lock/owner) || fail "the command did not run"
[[ $out == *tester* ]] || fail "the command ran without the lock: $out"
[ -z "$(lock)" ] || fail "the lock was not released after the command"

# 4. The user comes back between the idle check and the lock: it is given back, then taken when idle again.
printf '400\n10\n10\n400\n' > $T/idle
start=$(date +%s); out=$(bash $B/lock.sh echo ran) || fail "the command did not run"
[ "$out" != "${out%ran}" ] && [ $(( $(date +%s) - start )) -ge 5 ] || fail "the lock was not given back when the user returned"
[ -z "$(lock)" ] || fail "the lock was left after the command"
# 5. Idle is reached while another owner holds the lock, and the user is back when it frees: it must not take it.
mkdir $T/screen.lock; echo other > $T/screen.lock/owner; printf '400\n10\n' > $T/idle
bash $B/lock.sh true & p=$!; sleep 2; rm -r $T/screen.lock; sleep 6
[ -z "$(lock)" ] || { kill $p; fail "took the lock while the user was active"; }
kill $p; wait $p 2>/dev/null; [ -z "$(lock)" ] || fail "a lock was left"
# 6. A playing video counts as the user being there, however long since the last input.
echo 400 > $T/idle; echo '   pid 1(Google Chrome Helper): [0x1] 00:00:30 PreventUserIdleDisplaySleep named: "Video Wake Lock"' > $T/assertions
bash $B/lock.sh true & p=$!; sleep 2
[ -z "$(lock)" ] || { kill $p; fail "took the lock while a video was playing"; }
rm $T/assertions; wait $p || fail "the command did not run once the video stopped"
[ -z "$(lock)" ] || fail "the lock was left after the command"
rm -r $T; echo ok
