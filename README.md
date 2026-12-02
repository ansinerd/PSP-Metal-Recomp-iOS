# PSP-Metal-Recomp-iOS

Static Ahead-of-Time (AOT) PSP recompilation runtime and a clean, general-purpose **Apple Metal PSP Graphics Engine (`GeMetal`) backend** for **iOS (`arm64-apple-ios17.0`, no runtime JIT required)**.

Built on the MIT-licensed [`PSPRecomp`](framework/README.md) core and verified end-to-end with *Need for Speed: Most Wanted 5-1-0 (USA)* (`ULUS10036`), including full 3D rendering, audio, touch/controller support, and live `1×`–`4×` internal resolution scaling on iPhone hardware.

> **Legal Notice:** This repository contains **only** the recompilation framework, HLE kernel/devices, Metal/OpenGL graphics backends, and iOS runtime/UI code. No copyrighted game ISOs, decrypted `EBOOT.BIN` / `PRX` binaries, firmware files, or generated game AOT C++ sources are included. You must supply your own legally obtained PSP game dumps.

---

## Game profiles

The [God of War: Chains of Olympus iOS integration](profiles/god-of-war/README.md) includes the 0.9.5 Metal renderer, threaded runtime and live resolution menu.

## Architecture Highlights

### General-Purpose Metal GE Backend (`ios/Graphics/Metal/GeMetal.mm`)
`GeMetal` implements the abstract [`GeBackend`](profiles/racing/host/ge_backend.hpp) interface with zero game-specific logic:
- **Zero Per-Frame Allocation**: Single `MTLCommandBuffer` per frame, coalesced `MTLRenderCommandEncoder` reuse across draws on the same surface, and triple-buffered (`3 × 8 MiB`) `MTLBuffer` ring buffers gated by `dispatch_semaphore_t`.
- **Async 3-Frame Pipelining**: Presents via `[cmd presentDrawable:drawable]` and signals the semaphore in `addCompletedHandler:` without stalling the CPU every frame.
- **Full PSP GE Semantics**:
  - PSP alpha-in-stencil on `Depth32Float_Stencil8` with depth/color/stencil clears
  - All 5 PSP texture combine modes (`MODULATE`, `DECAL`, `BLEND`, `REPLACE`, `ADD`), `2×` color scale, texture-window wrap/clamp, alpha test, linear fog, and fixed blend factors
  - Render-to-texture + self-sampling feedback blits and row-tracked CPU↔VRAM synchronization
- **Graphics & Remaster Pipeline**:
  - Live `1× PSP` (`480×272`) up to `4× Ultra` (`1920×1088`) internal resolution scaling
  - **OLED Remaster** / **Crisp Natural** / **Classic** color-grading presets
  - 5-tap Contrast-Adaptive Sharpening (**RCAS**) & lightweight highlight/headlight bloom
  - Optional `2×` edge-aware UI/decal texture upscaling (`<= 256×256`) cached in a `1024`-entry LRU cache
  - Power-of-2 static texture mipmap generation (`[blit generateMipmapsForTexture:]`) + `8×` anisotropic filtering

### Native iOS Runtime, Audio & Controls (`ios/`)
- **Threaded GE Worker (`ios/Runtime/PSPRuntimeMetal.mm`)**: Runs GE list execution on a dedicated worker thread paired with `CADisplayLink` frame presentation.
- **Lock-Free Audio (`ios/Audio/PSPAudio.mm`)**: CoreAudio `RemoteIO` ring buffer (`44.1 kHz`) driven by PSP ATRAC/SAS HLE mixing.
- **Touch & Gamepad (`ios/Input/`, `ios/App/GameAppMetal.mm`)**:
  - Three touch steering layouts (**Steer ◀▶**, **Analog**, **D-Pad**) with live drag/pinch repositioning (`PSPControlLayout`) and haptics
  - Automatic `GCController` (`ExtendedGamepad`, analog stick + L2/R2 triggers) detection with touch auto-hide
  - Frosted-glass pause/settings sheet for live resolution, visual tone, sharpness, anisotropy, audio volume, and control layout

### PSP HLE & Video Fixes (`profiles/racing/host/`)
- `sceMpeg` video/audio ring-buffer packet stepping & PTS/DTS metadata (`mpeg.cpp`)
- `sceIoDevctl` Memory Stick / UMD status handling (`devices.cpp`)
- Headless OpenGL ES 3.0 backend (`ge_gl.cpp` / `ge_gl.hpp`) for rapid Linux testing

---

## Repository Structure

```text
.
├── framework/                  # MIT PSPRecomp static translator, ELF32 loader, analyzer, interpreter
├── profiles/racing/
│   ├── CMakeLists.txt
│   └── host/                   # PSP HLE kernel, GE frontend (ge.cpp), GeBackend, GeGl, sceMpeg, devices
├── ios/
│   ├── App/GameAppMetal.mm     # Native iOS ViewController, touch controls & frosted pause/settings sheet
│   ├── Audio/                  # CoreAudio RemoteIO ring buffer
│   ├── Graphics/Metal/         # GeMetal backend + PSPMetalView (CAMetalLayer)
│   ├── Input/                  # Touch stick/steer/D-Pad, layout editor, GCController manager
│   ├── Runtime/PSPRuntimeMetal.mm
│   ├── Resources/AppIconBase.png
│   ├── build_arm64.sh          # Clang ARM64 iOS cross-compile helper
│   └── package_ipa.py          # Mach-O check & IPA packager
└── .gitignore
```

---

## Building (Bring Your Own Game Dump & iOS SDK)

### Prerequisites
1. Legally obtained decrypted `EBOOT.BIN` and matching `.iso` (`ULUS10036` or target title).
2. Generated AOT C++ sources placed under `profiles/racing/generated/<game_id>/` using the `framework/` analyzer/codegen tools (plus `third_party/at3_standalone` from PPSSPP/FFmpeg LGPL 2.1+ and `at3_shim` per [`profiles/racing/third_party/README.md`](profiles/racing/third_party/README.md)).
3. **Linux test build**: CMake + Clang/GCC + EGL/OpenGL (`pspweb` / `pspweb_nfsmw510`).
4. **iOS cross-build**: `clang++-20`, `ld64.lld`, an Apple `iPhoneOS.sdk`, and Python `Pillow` (`PIL`).

### Linux Headless Verification Build
```bash
cmake -S profiles/racing -B build-linux
cmake --build build-linux -j
```

### iOS ARM64 Cross-Compile & IPA Packaging
```bash
# 1. Cross-compile host runtime + Metal backend + generated AOT units
IOS_SDK=/path/to/iPhoneOS.sdk \
PSP_GAME_ID=nfsmw510 \
bash ios/build_arm64.sh all

# 2. Link ARM64 Mach-O executable with ld64.lld
ld64.lld -arch arm64 -platform_version ios 17.0 17.0 \
  -syslibroot /path/to/iPhoneOS.sdk -dead_strip \
  @builds/ios-arm64/link_objects.txt \
  -framework Foundation -framework CoreFoundation -framework UIKit \
  -framework CoreGraphics -framework QuartzCore -framework Metal \
  -framework AVFoundation -framework AVFAudio -framework AudioToolbox \
  -framework GameController -lc++ -lSystem -lobjc \
  -o builds/ios-arm64/NFSMostWanted510

# 3. Package unsigned IPA (sign with your Apple developer certificate/sideload tool before installing)
PSP_EBOOT=/path/to/EBOOT.BIN \
PSP_ISO=/path/to/game.iso \
python3 ios/package_ipa.py
```

---

## License & Provenance
- `framework/` is licensed under the **MIT License** ([`framework/LICENSE`](framework/LICENSE)).
- See [`framework/docs/SOURCE_PROVENANCE.md`](framework/docs/SOURCE_PROVENANCE.md) for provenance and third-party license boundaries (`at3_standalone` is unmodified GNU LGPL 2.1+).
