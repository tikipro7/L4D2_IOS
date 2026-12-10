#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
LOCAL="${L4D2_LOCAL_DIR:-$ROOT/local/0131}"
REX_SRC="${REXGLUE_SOURCE:-$LOCAL/rexglue-source}"
REX_TAG="v0.13.1"
PATCH_DIR="$ROOT/runtime-patches"
MVK_VERSION="v1.4.2"
MVK_ARCHIVE="$LOCAL/MoltenVK-ios.tar"
MVK_ROOT="$LOCAL/MoltenVK"

mkdir -p "$LOCAL"

if [[ ! -d "$REX_SRC/.git" ]]; then
  git clone --branch "$REX_TAG" --recurse-submodules --depth 1 \
    https://github.com/rexglue/rexglue-sdk.git "$REX_SRC"
else
  git -C "$REX_SRC" fetch --tags --force
  git -C "$REX_SRC" checkout "$REX_TAG"
  git -C "$REX_SRC" submodule update --init --recursive
fi

actual_tag="$(git -C "$REX_SRC" describe --tags --exact-match HEAD)"
[[ "$actual_tag" == "$REX_TAG" ]] || { echo "Expected $REX_TAG, got $actual_tag" >&2; exit 2; }

# Apply the exact, ordered runtime patches shipped with the supplied RivalsiOS source.
for patch in "$PATCH_DIR"/*.patch; do
  if git -C "$REX_SRC" apply --check "$patch" >/dev/null 2>&1; then
    git -C "$REX_SRC" apply "$patch"
    echo "[APPLIED] $(basename "$patch")"
  elif git -C "$REX_SRC" apply --reverse --check "$patch" >/dev/null 2>&1; then
    echo "[ALREADY APPLIED] $(basename "$patch")"
  else
    echo "[ERROR] Patch does not apply cleanly: $patch" >&2
    exit 3
  fi
done

if [[ ! -f "$MVK_ARCHIVE" ]]; then
  curl -fL \
    "https://github.com/KhronosGroup/MoltenVK/releases/download/${MVK_VERSION}/MoltenVK-ios.tar" \
    -o "$MVK_ARCHIVE"
fi
mkdir -p "$MVK_ROOT"
if [[ ! -f "$MVK_ROOT/static/MoltenVK.xcframework/ios-arm64/libMoltenVK.a" ]]; then
  tar -xf "$MVK_ARCHIVE" --strip-components=2 -C "$MVK_ROOT"
fi

MVK_LIB="$MVK_ROOT/static/MoltenVK.xcframework/ios-arm64/libMoltenVK.a"
[[ -f "$MVK_LIB" ]] || { echo "Missing MoltenVK static iOS library: $MVK_LIB" >&2; exit 4; }

IOS_SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
BUILD="$LOCAL/runtime-ios"
cmake -S "$REX_SRC" -B "$BUILD" -G Ninja \
  -DCMAKE_SYSTEM_NAME=iOS \
  -DCMAKE_OSX_SYSROOT=iphoneos \
  -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET=18.0 \
  -DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY \
  -DCMAKE_MACOSX_BUNDLE=OFF \
  -DCMAKE_BUILD_TYPE=Release \
  -DREXGLUE_BUILD_TESTS=OFF \
  -DREXGLUE_ENABLE_TRACY=OFF \
  -DIconv_IS_BUILT_IN=OFF \
  -DIconv_LIBRARY="$IOS_SDK/usr/lib/libiconv.tbd" \
  -DREXGLUE_IOS_MOLTENVK_LIBRARY="$MVK_LIB"

cmake --build "$BUILD" --parallel "${BUILD_JOBS:-8}" --target \
  rexapp rexxam rexxbdm rexkernel rexppc rexbase \
  rexfilesystem rexapu rexhid rexui rexgpu-xenos-vulkan \
  rexapu-sdl3 rexhid-sdl3 rexui-sdl3

# CMake places shared libraries under their target directories. Copy them to
# the build root so workflow checks and artifacts have stable paths.
echo "[DYLIBS] Generated shared libraries:"
find "$BUILD" \( -type f -o -type l \) -name '*.dylib*' -print
find "$BUILD" -mindepth 2 \( -type f -o -type l \) -name '*.dylib' \
  -exec cp -Lf {} "$BUILD/" \;
echo "[DYLIBS] Copied to build root:"
find "$BUILD" -maxdepth 1 \( -type f -o -type l \) -name '*.dylib' -print
mkdir -p "$REX_SRC/out"
ln -sfn "$BUILD" "$REX_SRC/out/ios-arm64"

echo "$REX_SRC" > "$LOCAL/rexglue-source.path"
echo "$BUILD" > "$LOCAL/runtime-ios.path"
echo "[OK] ReXGlue $REX_TAG iOS runtime built: $BUILD"
