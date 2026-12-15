#!/usr/bin/env bash
# Independently test the three native Swift tools that the cross-build executes.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
scripts/fetch-toolchain-sources.sh
scripts/build-host-tablegen.sh configure
llvm="$ROOT/work/build/host-tablegen"
swift="$ROOT/work/src/swift"
out="$ROOT/work/ci/minimal-swift-bootstrap"
mkdir -p "$out/diagnostics"
ninja -C "$llvm" -j "${JOBS_N:-2}" LLVMSupport LLVMBitstreamReader

cat > "$out/CMakeLists.txt" <<'CMAKE'
cmake_minimum_required(VERSION 3.20)
project(AppwrightMinimalSwiftBootstrap LANGUAGES CXX)
set(CMAKE_CXX_STANDARD 17)
find_package(LLVM REQUIRED CONFIG)
if(NOT LLVM_ENABLE_RTTI)
  add_compile_options(-fno-rtti)
endif()
include_directories(SYSTEM ${LLVM_INCLUDE_DIRS})
include_directories("${SWIFT_SOURCE}/include" "${SWIFT_SOURCE}/stdlib/public")
add_library(swiftLocalization STATIC
  "${SWIFT_SOURCE}/lib/Localization/LocalizationFormat.cpp"
  "${SWIFT_SOURCE}/lib/Basic/Assertions.cpp")
target_link_libraries(swiftLocalization PUBLIC LLVMSupport LLVMBitstreamReader)
foreach(tool swift-def-to-strings-converter swift-serialize-diagnostics swift-compatibility-symbols)
  add_executable(${tool} "${SWIFT_SOURCE}/tools/${tool}/${tool}.cpp")
  target_link_libraries(${tool} PRIVATE swiftLocalization)
endforeach()
CMAKE

cmake -G Ninja -S "$out" -B "$out/build" -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_SYSROOT="$(xcrun --sdk macosx --show-sdk-path)" \
  -DCMAKE_CXX_COMPILER="$(xcrun -f clang++)" \
  -DLLVM_DIR="$llvm/lib/cmake/llvm" -DSWIFT_SOURCE="$swift"
ninja -C "$out/build" -j "${JOBS_N:-2}"
for tool in swift-def-to-strings-converter swift-serialize-diagnostics swift-compatibility-symbols; do
  test "$(xcrun lipo -archs "$out/build/$tool")" = arm64
  xcrun vtool -show-build "$out/build/$tool" | awk '$1 == "platform" && $2 == "MACOS" { mac=1 } END { exit !mac }'
done
"$out/build/swift-def-to-strings-converter" --output-directory "$out/diagnostics"
"$out/build/swift-serialize-diagnostics" --input-file-path "$out/diagnostics/en.strings" --output-directory "$out/diagnostics"
"$out/build/swift-compatibility-symbols" --output-filename "$out/compatibility-symbols"
test -s "$out/diagnostics/en.strings"
test -s "$out/diagnostics/en.db"
test -s "$out/compatibility-symbols"
