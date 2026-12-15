#!/usr/bin/env bash
# Assemble work/dist/resource-dir, the clang resource directory bundle-resources.sh copies into the app:
#   clang/include         clang's builtin headers from the iOS LLVM build (build-ios.sh ios llvm)
#   libclang_rt.ios.a     the compiler runtime for device and simulator, taken from Xcode's toolchain, thinned to arm64
#   libclang_rt.iossim.a
#
# usage: make-resource-dir.sh [all|ios]
# env: OUT (default work/dist/resource-dir), LLVM_BUILD (default work/build/ios/llvm)
# Warning: OUT is deleted (rm -rf) and recreated on every run, so point it only at a directory this script owns.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
case "${1:-all}" in
  all) LIBRARIES=(libclang_rt.ios.a libclang_rt.iossim.a) ;;
  ios) LIBRARIES=(libclang_rt.ios.a) ;;
  *) echo "usage: $0 [all|ios]" >&2; exit 2 ;;
esac
OUT=${OUT:-"$ROOT/work/dist/resource-dir"}
LLVM_BUILD=${LLVM_BUILD:-"$ROOT/work/build/ios/llvm"}

# Open-source clang uses a major-only directory. Xcode can use the full version.
HEADERS=$(ls -d "$LLVM_BUILD"/lib/clang/*/include 2>/dev/null | head -1)
[ -n "$HEADERS" ] || { echo "no clang headers in $LLVM_BUILD (run scripts/build-ios.sh ios llvm)" >&2; exit 1; }
HEADER_VERSION=$(basename "$(dirname "$HEADERS")")
XCODE_RESOURCE_DIR=$(xcrun clang -print-resource-dir)
RUNTIME_VERSION=$(basename "$XCODE_RESOURCE_DIR")
if [[ "${HEADER_VERSION%%.*}" != "${RUNTIME_VERSION%%.*}" ]]; then
  echo "Clang headers $HEADER_VERSION and Xcode runtime $RUNTIME_VERSION have different major versions" >&2
  exit 1
fi
RT="$XCODE_RESOURCE_DIR/lib/darwin"
for lib in "${LIBRARIES[@]}"; do
  [ -f "$RT/$lib" ] || { echo "missing $RT/$lib" >&2; exit 1; }
done

rm -rf "$OUT"; mkdir -p "$OUT/clang"
rsync -a "$HEADERS/" "$OUT/clang/include/"
# Xcode's archives are fat (armv7 ... arm64e). A signer that sniffs CAFEBABE then tries to sign each ar slice and
# rejects the IPA ("not a little-endian 64-bit Mach-O"), and the guest only ever links arm64.
for lib in "${LIBRARIES[@]}"; do
  architectures=$(xcrun lipo -archs "$RT/$lib")
  case " $architectures " in
    ' arm64 ') cp "$RT/$lib" "$OUT/$lib" ;;
    *' arm64 '*) xcrun lipo -thin arm64 "$RT/$lib" -output "$OUT/$lib" ;;
    *) echo "$RT/$lib has no arm64 slice" >&2; exit 1 ;;
  esac
done
echo "resource-dir: $(ls "$OUT/clang/include" | wc -l | tr -d ' ') headers, clang $HEADER_VERSION -> $OUT"
