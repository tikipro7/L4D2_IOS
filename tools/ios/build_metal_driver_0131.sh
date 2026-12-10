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

# XeniOS documents this as its iOS device Release build path.
(
  cd "$XENIOS_SOURCE"
  ./xb build --target_os=ios --config=release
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
xcrun lipo -verify_arch arm64 "$DRIVER"
echo "[OK] Metal driver built: $DRIVER"
