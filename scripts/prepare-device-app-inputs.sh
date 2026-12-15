#!/usr/bin/env bash
# Stage device-only inputs that can be prepared while ToolchainKit builds.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
mkdir -p work/ci

scripts/retag-plugins.sh ios > work/ci/retag-plugins.log 2>&1 &
macros=$!
trap 'kill "$macros" 2>/dev/null || true; cat work/ci/retag-plugins.log' EXIT

scripts/fetch-lc-deps.sh
(
  cd host
  xcodegen generate
  xcodebuild -resolvePackageDependencies -project OnDeviceSwift.xcodeproj \
    -scheme OnDeviceSwift -sdk iphoneos -destination generic/platform=iOS \
    -clonedSourcePackagesDirPath "$ROOT/work/ci/source-packages"
  cp OnDeviceSwift.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved \
    ../work/ci/Appwright.Package.resolved
)
wait "$macros"
cat work/ci/retag-plugins.log
trap - EXIT

tar -cf - vendor/LiveContainer/Dependencies work/dist/macro-plugins/ios \
  work/ci/source-packages work/ci/Appwright.Package.resolved |
  gzip -1 > work/ci/appwright-app-inputs.tar.gz
