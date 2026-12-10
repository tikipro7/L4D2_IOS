#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
LOCAL="${L4D2_LOCAL_DIR:-$ROOT/local/0131}"
BACKEND="${1:-vulkan}"

case "$BACKEND" in
  vulkan)
    printf '%s\n' \
      '--gpu.driver=vulkan' \
      '--gpu.vulkan.readback_memexport=true' \
      '--gpu.xenos.readback_memexport_fast=false' \
      '--gpu.vulkan.async_skip_incomplete_frames=false'
    ;;
  metal)
    DRIVER="$ROOT/local/xenios-gpu/ios/librexgpu-xenos-metal.dylib"
    test -f "$DRIVER" || { echo "Metal driver missing: $DRIVER" >&2; exit 2; }
    printf '%s\n' '--gpu.driver=metal'
    ;;
  *) echo "Usage: $0 {vulkan|metal}" >&2; exit 64 ;;
esac
