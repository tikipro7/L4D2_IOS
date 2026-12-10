# L4D2 ReXGlue 0.13.1 + XeniOS Metal backend overlay

This overlay vendors the exact Metal driver glue and ReXGlue runtime patch series
from the supplied `RivalsiOS-main.zip`.

Pinned inputs:
- ReXGlue SDK: `v0.13.1`
- XeniOS: `0761cac73`
- MoltenVK: `v1.4.2` (Vulkan fallback only)
- Metal driver module name: `rexgpu-xenos-metal`
- ReXGlue driver selector: `--gpu.driver=metal` or `--gpu.driver=vulkan`

## Included runtime fixes

The ordered `runtime-patches/` series is the RivalsiOS runtime series for ReXGlue
0.13.1. In particular:
- `0003-ios-metal-presentation.patch`: UIKit Metal presentation.
- `0007-sdl-display-pixel-density.patch`: display pixel density handling.
- `0013-resolve-to-texture.patch`: Xenos resolve path.
- `0016-memexport-readback-changed-words.patch`: avoids copying unchanged GPU
  memexport words back over newer CPU writes in the Vulkan readback path.

The Vulkan arguments emitted by `backend_args_0131.sh` are copied from the
RivalsiOS launcher, not guessed:
- `--gpu.vulkan.readback_memexport=true`
- `--gpu.xenos.readback_memexport_fast=false`
- `--gpu.vulkan.async_skip_incomplete_frames=false`

## Build

```bash
tools/ios/prepare_rexglue_0131.sh
tools/ios/build_metal_driver_0131.sh
tools/ios/backend_args_0131.sh vulkan
tools/ios/backend_args_0131.sh metal
```

`build_metal_driver_0131.sh` builds XeniOS at the pinned commit using its
documented `./xb build --target_os=ios --config=release` flow, then runs the
vendor `metal-driver/build-ios.sh`.

## Integration gate — do not bypass

This is the graphics/runtime overlay, not a claim that the existing L4D2 app
has already been ported to the ReXGlue 0.13.1 application lifecycle.

The supplied L4D2 tree still uses the legacy `rex::ReXApp` / `gpu_plugin` /
`gpu_backend` path and a monolithic `librexruntime.dylib` + `librexgpu-xenos.dylib`
bundle. ReXGlue 0.13.1 and RivalsiOS use the `rex::app::TitleApp` lifecycle and
module drivers (`--gpu.driver=...`, `rexgpu-xenos-vulkan`,
`rexgpu-xenos-metal`). The L4D2 generated `gen.tar.gz` and its 22 module XEX
inputs were not present in the supplied ZIP, so the 0.13.1 codegen output and
app/module ABI cannot be regenerated or compiled in this environment.

Do not point the existing 0.10.0 app at these 0.13.1 libraries. The next
required migration is to regenerate the 22 L4D2 modules with the 0.13.1
codegen and port `ios/src/game_entry.mm`, `ios/src/ios_main.mm`,
`ios/CMakeLists.txt`, `tools/package_ipa.py`, and the Actions workflow to the
0.13.1 TitleApp/module-driver layout. Keep the existing 0.10.0 workflow as the
rollback path until the new app builds and passes a device boot test.

The Metal driver is built for iOS 26.0+, matching the supplied RivalsiOS build
script. The Vulkan fallback can retain the app's lower deployment target.
