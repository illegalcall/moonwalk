#!/bin/bash
# Draws the floating parts on a photo, a white and a dark page in windows behind all others and takes their pictures.
# The test process has no Screen Recording permission, so this shell takes each picture the test asks for.
# usage: bench/gallery.sh [DIR] [TEST FILTER]
R=$(cd "$(dirname "$0")/.." && pwd); G=${1:-/tmp/mw/gallery}; F=${2:-gallery}
mkdir -p "$G"; rm -f "$G"/*.req "$G"/stop
(while :; do
  for r in "$G"/*.req; do
    [ -e "$r" ] || continue
    read -r wid name < "$r"; rm -f "$r"
    screencapture -x -o -l "$wid" "$G/$name.tmp.png" && mv "$G/$name.tmp.png" "$G/$name.png"
  done
  [ -e "$G/stop" ] && { rm -f "$G/stop"; exit 0; }
  sleep 0.05
done) &
cd "$R/client" && MW_GALLERY="$G" swift test --filter "$F"
touch "$G/stop"
