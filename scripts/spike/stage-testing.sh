#!/usr/bin/env bash
# Guest tests spike: copy Swift Testing's runtime from local Xcode into work/dist/testing/<ios|sim>/:
# Testing.framework, its cross-import overlays (_Testing_*.framework: Testing.swiftcrossimport names one per
# framework, so `import Testing` + `import UIKit` needs _Testing_UIKit) and lib_TestingInterop.dylib (Testing's @rpath dep).
# bundle-resources.sh puts the sim copy in the app; the device copy moves into the SDK fetch in Phase 1.
#
# usage: stage-testing.sh ios|sim
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
case ${1:?ios|sim} in
  ios) PLAT=iPhoneOS ;;
  sim) PLAT=iPhoneSimulator ;;
  *) echo "usage: $0 ios|sim" >&2; exit 2 ;;
esac
DEV="$(xcode-select -p)/Platforms/$PLAT.platform/Developer"
OUT="$ROOT/work/dist/testing/$1"
rm -rf "$OUT"; mkdir -p "$OUT"
rsync -a "$DEV/Library/Frameworks/Testing.framework" "$DEV/Library/Frameworks"/_Testing_*.framework \
  "$DEV/usr/lib/lib_TestingInterop.dylib" "$OUT/"
du -sh "$OUT"
