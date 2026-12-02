# God of War: Chains of Olympus on iOS

This directory contains the iOS integration source from version 0.9.5 (build 17) of the PSP port. The app and Metal shaders compiled for arm64 iOS. Combat performance and audio quality for this revision still need measurement on an iPhone.

## Integration

Use these Objective-C++ sources in the Chains of Olympus target alongside the matching PSP host kernel, recompiled guest modules, audio, input and Metal view. Select this directory's GeMetal header and implementation together. Compile GeWorker.mm in place of the host ge_worker.cpp. The guest-memory implementation must call the hooks declared in PSPVramAccess.hpp for CPU accesses to graphics memory.

The app expects the user's local module at game/EBOOT.BIN and the extracted disc filesystem at game/disc inside the app bundle. Supply the matching game-specific AOT objects and host dependencies locally. This source drop covers the iOS integration portion of the build.

## What changed in 0.9.5

The runtime starts the PSP graphics engine on a dedicated worker and gives each kernel frame a 16 ms scheduling budget. The Metal backend batches draws into frame command buffers and reuses vertex and index buffers. Explicit CPU accesses to rendered VRAM ranges synchronize with the worker. The graphics menu supports live resolution changes from 1x through 4x and optional sharpening.

During play, Documents/MetalPerformance.log records game framebuffer flips per second, time inside the kernel frame call, graphics-worker activity, draws, uploads and readbacks. Kernel and graphics-worker times can overlap.
