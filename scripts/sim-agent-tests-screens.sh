#!/usr/bin/env bash
# The `test` tool's chat-feed cards via `-ui-demo agent-chat-tests` (see UIDemo+Steps.swift): a failing run, the
# passing rerun and a timed-out filtered run, in light, dark and light at AX5.
# Writes work/dist/screens/tests-card-{light,dark,ax5,ax5-y<scroll>}.png.
#
# usage: sim-agent-tests-screens.sh   (expects the Debug app installed on work/sim-udid)
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
UDID=$(cat "$ROOT/work/sim-udid")
BUNDLE=studio.blackpaw.appwright
SHOTS="$ROOT/work/dist/screens"
SETTLE_SECONDS=6
mkdir -p "$SHOTS"

cleanup() {
  xcrun simctl ui "$UDID" appearance light >/dev/null 2>&1 || true
  xcrun simctl ui "$UDID" content_size large >/dev/null 2>&1 || true
  xcrun simctl terminate "$UDID" "$BUNDLE" >/dev/null 2>&1 || true
}
trap cleanup EXIT

shoot() {  # shoot <appearance> <content size> <file name>
  xcrun simctl ui "$UDID" appearance "$1" >/dev/null
  xcrun simctl ui "$UDID" content_size "$2" >/dev/null
  xcrun simctl terminate "$UDID" "$BUNDLE" >/dev/null 2>&1 || true
  xcrun simctl launch "$UDID" "$BUNDLE" -ui-demo agent-chat-tests ${SCROLL_Y:+-ui-demo-scroll-y "$SCROLL_Y"} >/dev/null
  sleep $SETTLE_SECONDS
  xcrun simctl io "$UDID" screenshot "$SHOTS/$3.png" >/dev/null 2>&1
  echo "$3.png"
}

shoot light large tests-card-light
shoot dark large tests-card-dark
shoot light accessibility-extra-extra-extra-large tests-card-ax5
# The cards below the first screen at AX5, one page per capture (DEBUG -ui-demo-scroll-y).
for y in 700 1400 2100; do
  SCROLL_Y=$y shoot light accessibility-extra-extra-extra-large "tests-card-ax5-y$y"
done
