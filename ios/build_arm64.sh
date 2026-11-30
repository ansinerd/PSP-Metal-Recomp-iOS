#!/usr/bin/env bash
set -euo pipefail

PHASE="${1:-all}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

SDK="${IOS_SDK:-/mnt/c/NXNative/NXNativeWindows/win/sdk/out/iPhoneOS.sdk}"
ROOT="${PSP_RECOMP_ROOT:-$(cd "$SCRIPT_DIR/.." && pwd)}"
GAME_ID="${PSP_GAME_ID:-nfsmw510}"
FW="$ROOT/framework"
PROF="$ROOT/profiles/racing"
HOST="$PROF/host"
GEN="$PROF/generated/$GAME_ID"
AT3="$PROF/third_party/at3_standalone"
SHIM="$PROF/third_party/at3_shim"
IOS="$ROOT/ios"

OUT="${PSP_RECOMP_OUT:-$HOME/PSPRacingNative/build-ios-arm64}"
WIN_OUT="$ROOT/builds/ios-arm64"
mkdir -p "$OUT"/{core,atrac,backend,ios,game} "$WIN_OUT"/{core,atrac,backend,ios,game}

COMMON_FLAGS=(
    --target=arm64-apple-ios17.0
    -isysroot "$SDK"
    -stdlib=libc++
    -std=c++20
    -fPIC
    -DPSPRECOMP_AOT_ASSUME_NO_WRITE_WATCH
)

HOST_INCLUDES=(
    -I"$FW/include"
    -I"$PROF"
    -I"$HOST"
    -I"$GEN"
    -I"$AT3"
    -I"$SHIM"
    -I"$IOS/Audio"
    -I"$IOS/Input"
    -I"$IOS/Graphics/Metal"
)

compile_cpp() {
    local opt="$1" src="$2" dst="$3"
    shift 3
    if [ -s "$dst" ] && [ "$dst" -nt "$src" ]; then
        return 0
    fi
    clang++-20 "${COMMON_FLAGS[@]}" "$opt" "$@" -c "$src" -o "$dst.tmp"
    mv "$dst.tmp" "$dst"
}
export -f compile_cpp
export SDK

compile_host_group() {
    echo "=== Compiling core (9 files) ==="
    for f in decoder deflate elf32 guest_memory interpreter nid_registry program_analysis runtime sha256; do
        compile_cpp -O2 "$FW/src/$f.cpp" "$OUT/core/$f.o" -I"$FW/include" -Wall -Wextra
    done

    echo "=== Compiling at3_standalone (9 files) ==="
    for f in atrac atrac3 atrac3plus atrac3plusdec atrac3plusdsp compat fft get_bits mem; do
        compile_cpp -O2 "$AT3/$f.cpp" "$OUT/atrac/$f.o" -I"$SHIM" -I"$AT3" -w
    done

    echo "=== Compiling host backend (14 files) ==="
    for f in atrac devices font ge ge_worker io kernel modules mpeg pgd sas savedata webfs; do
        compile_cpp -O2 "$HOST/$f.cpp" "$OUT/backend/$f.o" "${HOST_INCLUDES[@]}" -Wall -Wextra
    done
    if [ ! -f "$GEN/modules_table.cpp" ]; then
        compile_cpp -O2 "$HOST/no_modules.cpp" "$OUT/backend/no_modules.o" "${HOST_INCLUDES[@]}"
    fi
    if [ ! -f "$GEN/dynamic_code.cpp" ]; then
        compile_cpp -O2 "$HOST/no_dynamic_code.cpp" "$OUT/backend/no_dynamic_code.o" "${HOST_INCLUDES[@]}"
    fi

    echo "=== Compiling iOS Metal, Audio, Input, Runtime & App ==="
    local OBJC_FLAGS=(-fobjc-arc -fblocks -Wall -Wextra)
    compile_cpp -O2 "$IOS/Graphics/Metal/GeMetal.mm"      "$OUT/ios/GeMetal.o"      "${HOST_INCLUDES[@]}" "${OBJC_FLAGS[@]}"
    compile_cpp -O2 "$IOS/Graphics/Metal/PSPMetalView.mm" "$OUT/ios/PSPMetalView.o" "${HOST_INCLUDES[@]}" "${OBJC_FLAGS[@]}"
    compile_cpp -O2 "$IOS/Audio/PSPAudio.mm"              "$OUT/ios/PSPAudio.o"     "${HOST_INCLUDES[@]}" "${OBJC_FLAGS[@]}"
    compile_cpp -O2 "$IOS/Input/PSPControllerManager.mm"  "$OUT/ios/PSPControllerManager.o" "${HOST_INCLUDES[@]}" "${OBJC_FLAGS[@]}"
    compile_cpp -O2 "$IOS/Input/PSPStickView.mm"          "$OUT/ios/PSPStickView.o" "${HOST_INCLUDES[@]}" "${OBJC_FLAGS[@]}"
    compile_cpp -O2 "$IOS/Input/PSPControlLayout.mm"      "$OUT/ios/PSPControlLayout.o" "${HOST_INCLUDES[@]}" "${OBJC_FLAGS[@]}"
    compile_cpp -O2 "$IOS/Runtime/PSPRuntimeMetal.mm"     "$OUT/ios/PSPRuntimeMetal.o" "${HOST_INCLUDES[@]}" "${OBJC_FLAGS[@]}"
    compile_cpp -O2 "$IOS/App/GameAppMetal.mm"            "$OUT/ios/GameAppMetal.o" "${HOST_INCLUDES[@]}" "${OBJC_FLAGS[@]}"
}

compile_host_group

if [ "$PHASE" = "host" ]; then
    echo "=== Host ARM64 compilation passed ==="
    exit 0
fi

echo "=== Compiling generated AOT units at -O2 (ext4 fast staging) ==="
SRC_CACHE="${PSP_RECOMP_SRC_CACHE:-$HOME/PSPRacingNative/aot-src-cache}"
mkdir -p "$SRC_CACHE"/{include,host,generated}
cp -au "$FW/include/." "$SRC_CACHE/include/"
cp -au "$HOST/." "$SRC_CACHE/host/"
cp -au "$GEN/." "$SRC_CACHE/generated/"

mapfile -d '' GEN_SRCS < <(find "$SRC_CACHE/generated" -type f -name '*.cpp' -print0 | sort -z)
echo "Found ${#GEN_SRCS[@]} AOT source files"

compile_aot_one() {
    local src="$1"
    local rel="${src#$SRC_CACHE/generated/}"
    local obj="$OUT/game/${rel%.cpp}.o"
    mkdir -p "$(dirname "$obj")"
    if [ -s "$obj" ] && [ "$obj" -nt "$src" ]; then
        return 0
    fi
    clang++-20 --target=arm64-apple-ios17.0 -isysroot "$SDK" -stdlib=libc++ -std=c++20 \
        -O2 -fPIC -w -DPSPRECOMP_AOT_ASSUME_NO_WRITE_WATCH \
        -I"$SRC_CACHE/include" -I"$SRC_CACHE/host" -I"$SRC_CACHE/generated" \
        -c "$src" -o "$obj.tmp"
    mv "$obj.tmp" "$obj"
}
export -f compile_aot_one
export SRC_CACHE OUT

START=$(date +%s)
printf '%s\0' "${GEN_SRCS[@]}" | xargs -0 -n 1 -P 6 bash -c 'compile_aot_one "$1"' _
echo "AOT compilation finished in $(($(date +%s) - START))s"

echo "=== Syncing objects and writing filelist ==="
cp -a "$OUT"/{core,atrac,backend,ios,game} "$WIN_OUT/"
WIN_OUT="$WIN_OUT" python3 - <<'PY'
import os
from pathlib import Path
win_out = Path(os.environ["WIN_OUT"])
objs = sorted(win_out.rglob("*.o"))
win_paths = [str(p).replace("/mnt/c/", "C:/") for p in objs]
(win_out / "link_objects.txt").write_text("\n".join(win_paths) + "\n", encoding="utf-8")
print(f"Wrote {len(win_paths)} objects to link_objects.txt")
PY
