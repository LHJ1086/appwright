#!/usr/bin/env bash
# Check the packaged IPA on macOS before sending it through a sideload signer.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
IPA=${1:?usage: verify-device-ipa.sh <ipa>}
"$ROOT/scripts/check-ipa-signable.sh" "$IPA"

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
unzip -q "$IPA" -d "$stage"
app="$stage/Payload/Appwright.app"
required=(
  Info.plist Appwright LICENSE NOTICE
  PlugIns/LiveProcess.appex/LiveProcess
  PlugIns/AppwrightActivity.appex/AppwrightActivity
  Frameworks/LiveContainerShared.framework/LiveContainerShared
  Frameworks/OpenSSL.framework/OpenSSL
  Frameworks/ZSign.dylib
  Frameworks/libSwiftInProcPluginServer.dylib
  Frameworks/libTestingMacros.dylib
  ResourceDir/clang/include/stddef.h
  ResourceDir/libclang_rt.ios.a
)
indexes=$(python3 -I "$ROOT/scripts/sdk-index/pins.py" resources)
while IFS= read -r index; do
  required+=("SDKIndex/$index.json")
done <<< "$indexes"
for item in "${required[@]}"; do
  if [[ ! -s "$app/$item" ]]; then
    echo "Missing from IPA: $item" >&2
    exit 1
  fi
done
test ! -e "$app/SDK/iphoneos"
test ! -e "$app/SDK/iphonesimulator"
test ! -e "$app/ResourceDir/libclang_rt.iossim.a"

while IFS= read -r -d '' binary; do
  [[ "$(head -c 4 "$binary" | xxd -p)" == cffaedfe ]] || continue
  if [[ "$(xcrun lipo -archs "$binary")" != arm64 ]] ||
    ! xcrun vtool -show-build "$binary" | awk '$1 == "platform" && $2 == "IOS" { found=1 } END { exit !found }'; then
    echo "Expected an ARM64 iOS device binary: ${binary#"$app"/}" >&2
    exit 1
  fi
done < <(find "$app" -type f -print0)
codesign --verify --deep --strict "$app"
echo "Verified ARM64 iOS binaries, required resources, and ad hoc signatures"
