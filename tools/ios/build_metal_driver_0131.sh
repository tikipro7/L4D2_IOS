#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
LOCAL="${L4D2_LOCAL_DIR:-$ROOT/local/0131}"
REX_SRC="${REXGLUE_SOURCE:-$LOCAL/rexglue-source}"
XENIOS_SOURCE="${XENIOS_SOURCE:-$LOCAL/XeniOS}"
XENIOS_COMMIT="0761cac73829cbb7dc2b85ba4060fe01e6d4bb27"
XENIOS_BUILD="${XENIOS_BUILD:-$XENIOS_SOURCE/build-ios}"

if [[ ! -d "$REX_SRC/.git" ]]; then
  bash "$ROOT/tools/ios/prepare_rexglue_0131.sh"
fi

if [[ ! -d "$XENIOS_SOURCE/.git" ]]; then
  git clone https://github.com/xenios-jp/XeniOS.git "$XENIOS_SOURCE"
fi
git -C "$XENIOS_SOURCE" fetch origin "$XENIOS_COMMIT"
git -C "$XENIOS_SOURCE" checkout --detach "$XENIOS_COMMIT"
actual="$(git -C "$XENIOS_SOURCE" rev-parse HEAD)"
[[ "$actual" == "$XENIOS_COMMIT"* ]] || {
  echo "XeniOS commit mismatch: expected $XENIOS_COMMIT, got $actual" >&2
  exit 2
}

# Build XeniOS for iOS using its official CMake configuration. The Metal
# driver scripts expect a single-config Ninja tree at build-ios.
(
  cd "$XENIOS_SOURCE"
  ./xenia-build.py slang
  git submodule update --init --depth=1 -j"$(sysctl -n hw.ncpu)" \
    $(grep -oE 'path = .+' .gitmodules | sed 's/path = //' \
      | grep -Ev '^(third_party/DirectXShaderCompiler|third_party/mesa)$')
  git submodule update --init --recursive --depth=1 \
    -j"$(sysctl -n hw.ncpu)" third_party/wxWidgets
  ./xenia-build.py fetchdata

  cmake -S . -B build-host -G Ninja -DCMAKE_BUILD_TYPE=Release
  cmake --build build-host --target xenia-shader-cc
  shader_cc="$(find "$XENIOS_SOURCE/build-host" -type f -name xenia-shader-cc -perm -u+x -print -quit)"
  test -n "$shader_cc"

  cmake -S . -B "$XENIOS_BUILD" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_SYSTEM_NAME=iOS \
    -DCMAKE_OSX_SYSROOT=iphoneos \
    -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=26.0 \
    -DXENIA_BUILD_IOS_TRACE_APP=OFF \
    -DXENIA_IOS_COMPATIBILITY_DATA_DIR="$XENIOS_SOURCE/build/data_repos/game-compatibility" \
    -DXENIA_IOS_HOST_SHADER_COMPILER="$shader_cc"
  cmake --build "$XENIOS_BUILD" --parallel "${BUILD_JOBS:-8}" \
    --target xenia-gpu xenia-gpu-metal xenia-ui-metal
)

test -f "$XENIOS_BUILD/obj/iOS/libxenia-ui-metal.a" || {
  echo "Expected XeniOS iOS Metal libraries under $XENIOS_BUILD/obj/iOS; set XENIOS_BUILD to the actual build directory." >&2
  find "$XENIOS_SOURCE" -path '*/obj/iOS/libxenia-ui-metal.a' -print >&2 || true
  exit 3
}

XENIOS_SOURCE="$XENIOS_SOURCE" \
XENIOS_BUILD="$XENIOS_BUILD" \
REXGLUE_SDK="$REX_SRC" \
REXGLUE_SOURCE="$REX_SRC" \
  sh "$ROOT/metal-driver/build-ios.sh"

DRIVER="$ROOT/local/xenios-gpu/ios/librexgpu-xenos-metal.dylib"
test -f "$DRIVER"
xcrun lipo "$DRIVER" -verify_arch arm64
echo "[OK] Metal driver built: $DRIVER"
