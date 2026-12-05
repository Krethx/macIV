#!/bin/bash
# build_ipa.sh - Build and export an iOS/iPadOS .ipa for Grand Theft Auto IV (macIV)
#
# Invoked by quick-install.sh --ipa.
# Produces ~/Downloads/Grand Theft Auto IV.ipa (no on-screen touch HUD;
# requires a game controller or keyboard/mouse setup on iPhone & iPad).
set -euo pipefail

: "${ASSET_SRC:?ASSET_SRC is required}"
: "${BUILDER_APP:?BUILDER_APP is required}"
: "${BUILDER_SHA256:?BUILDER_SHA256 is required}"
: "${DL:=$HOME/Downloads}"
: "${APP_NAME:=Grand Theft Auto IV}"
: "${IPA_WITH_DATA:=no}"
: "${ASI_STAMP:=none}"

KIT_DIR="$BUILDER_APP/Contents/Resources/kit"
IOS_DIR="/tmp/maciv_ios_builder"
SRC_DIR="$IOS_DIR/src"
APPLE_DIR="$IOS_DIR/apple"
PREFIX="$APPLE_DIR/prefix-ios"
DEPS_WORK="$APPLE_DIR/deps-ios"
BUILD_IOS="$APPLE_DIR/build-ios"
LLVM_ROOT="$IOS_DIR/llvm-root"
REPO_DIR="$IOS_DIR/liberty-pro-max"

LPM_TAG="v0.6.0-beta"
X86RECOMP_COMMIT="94d677cb5347886ca95f2a0b63f505468d90b2ab"

say() { printf '\n==> %s\n' "$1"; }
die() { printf '✘ error: %s\n' "$1" >&2; exit 1; }

# ---------------------------------------------------------------------------
# 1. Verify Xcode iOS SDK & build prerequisites
# ---------------------------------------------------------------------------
if ! xcrun --sdk iphoneos --show-sdk-path >/dev/null 2>&1; then
    die "iOS SDK not found. Full Xcode.app (not Command Line Tools alone) is required for --ipa export. Install Xcode and run: sudo xcode-select -s /Applications/Xcode.app/Contents/Developer"
fi

MISSING_PKGS=()
for tool_pkg in "cmake:cmake" "ninja:ninja" "pkg-config:pkg-config" "glslangValidator:glslang" "spirv-cross:spirv-cross"; do
    bin="${tool_pkg%%:*}"
    pkg="${tool_pkg##*:}"
    if ! command -v "$bin" >/dev/null 2>&1; then
        MISSING_PKGS+=("$pkg")
    fi
done
for tool in git curl unzip; do
    command -v "$tool" >/dev/null 2>&1 || die "Missing required system tool: $tool"
done
if [ ${#MISSING_PKGS[@]} -gt 0 ]; then
    if command -v brew >/dev/null 2>&1; then
        say "Installing missing build tools via Homebrew (${MISSING_PKGS[*]})..."
        brew install "${MISSING_PKGS[@]}"
    else
        die "Missing required tools (${MISSING_PKGS[*]}). Install Homebrew or these packages and retry."
    fi
fi

mkdir -p "$SRC_DIR" "$APPLE_DIR" "$LLVM_ROOT/include/llvm/Demangle" "$LLVM_ROOT/include/llvm/Config"
cat > "$LLVM_ROOT/include/llvm/Config/llvm-config.h" << 'EOF'
#ifndef LLVM_CONFIG_H
#define LLVM_CONFIG_H
#define LLVM_BUILD_STATIC 1
#endif
EOF

# ---------------------------------------------------------------------------
# 2. Fetch Liberty Pro Max & x86recomp sources (cached by tag/commit)
# ---------------------------------------------------------------------------
if [ "$(cat "$REPO_DIR/.maciv-tag" 2>/dev/null || echo "")" != "$LPM_TAG" ] || [ ! -f "$REPO_DIR/CMakeLists.txt" ]; then
    say "Downloading Liberty Pro Max ($LPM_TAG) & x86recomp runtime sources..."
    rm -rf "$REPO_DIR"
    mkdir -p "$REPO_DIR/vendor/x86recomp"
    curl -fsSL "https://github.com/Awis13/liberty-pro-max/archive/refs/tags/${LPM_TAG}.tar.gz" \
        | tar -xz --strip-components=1 -C "$REPO_DIR"
    curl -fsSL "https://github.com/Awis13/x86recomp/archive/${X86RECOMP_COMMIT}.tar.gz" \
        | tar -xz --strip-components=1 -C "$REPO_DIR/vendor/x86recomp"
    printf '%s\n' "$LPM_TAG" > "$REPO_DIR/.maciv-tag"
fi

# ---------------------------------------------------------------------------
# 3. Build iOS dependencies (SDL3, glslang, SPIRV-Cross, FFmpeg, LLVM Demangle)
# ---------------------------------------------------------------------------
DEPS_STAMP="ios-v1-sdl3.4.18-ff9.0.2-gl16.6.0-llvm22.1.8"
if [ "$(cat "$PREFIX/.maciv-deps" 2>/dev/null || echo "")" != "$DEPS_STAMP" ]; then
    say "Fetching iOS third-party dependencies (first run takes ~10-15 min, cached afterward)..."
    (
        cd "$SRC_DIR"
        [ -d SDL3-3.4.18 ] || curl -fsSL "https://github.com/libsdl-org/SDL/releases/download/release-3.4.18/SDL3-3.4.18.tar.gz" | tar -xz
        [ -d ffmpeg-9.0.2 ] || curl -fsSL "https://ffmpeg.org/releases/ffmpeg-9.0.2.tar.xz" | tar -xJ
        [ -d glslang ] || git clone -q --depth 1 --branch 16.6.0 https://github.com/KhronosGroup/glslang
        [ -d spirv-cross ] || git clone -q --depth 1 --branch vulkan-sdk-1.4.363.0 https://github.com/KhronosGroup/SPIRV-Cross spirv-cross
        if [ ! -d llvm-demangle ]; then
            mkdir -p llvm-demangle
            for f in Demangle.cpp DLangDemangle.cpp ItaniumDemangle.cpp MicrosoftDemangle.cpp MicrosoftDemangleNodes.cpp RustDemangle.cpp; do
                curl -fsSL -o "llvm-demangle/$f" \
                    "https://raw.githubusercontent.com/llvm/llvm-project/llvmorg-22.1.8/llvm/lib/Demangle/$f"
            done
        fi
    )
    for h in Demangle.h DemangleConfig.h ItaniumDemangle.h ItaniumNodes.def MicrosoftDemangle.h MicrosoftDemangleNodes.h StringViewExtras.h Utility.h; do
        [ -f "$LLVM_ROOT/include/llvm/Demangle/$h" ] || curl -fsSL -o "$LLVM_ROOT/include/llvm/Demangle/$h" \
            "https://raw.githubusercontent.com/llvm/llvm-project/llvmorg-22.1.8/llvm/include/llvm/Demangle/$h"
    done

    CMAKE_COMMON=(
        -G Ninja
        -DCMAKE_SYSTEM_NAME=iOS
        -DCMAKE_OSX_ARCHITECTURES=arm64
        -DCMAKE_OSX_DEPLOYMENT_TARGET=17.0
        -DCMAKE_BUILD_TYPE=Release
        -DCMAKE_INSTALL_PREFIX="$PREFIX"
    )

    say "Building iOS SDL3..."
    cmake -S "$SRC_DIR/SDL3-3.4.18" -B "$DEPS_WORK/sdl3" "${CMAKE_COMMON[@]}" \
        -DSDL_SHARED=ON -DSDL_STATIC=OFF -DSDL_TEST_LIBRARY=OFF -DSDL_EXAMPLES=OFF > "$APPLE_DIR/deps-ios-sdl3.log"
    cmake --build "$DEPS_WORK/sdl3" >> "$APPLE_DIR/deps-ios-sdl3.log"
    cmake --install "$DEPS_WORK/sdl3" > /dev/null

    say "Building iOS glslang & SPIRV-Cross..."
    cmake -S "$SRC_DIR/glslang" -B "$DEPS_WORK/glslang" "${CMAKE_COMMON[@]}" \
        -DBUILD_SHARED_LIBS=OFF -DENABLE_GLSLANG_BINARIES=OFF -DENABLE_OPT=OFF \
        -DGLSLANG_TESTS=OFF -DBUILD_EXTERNAL=OFF -DENABLE_HLSL=ON > "$APPLE_DIR/deps-ios-glslang.log"
    cmake --build "$DEPS_WORK/glslang" >> "$APPLE_DIR/deps-ios-glslang.log"
    cmake --install "$DEPS_WORK/glslang" > /dev/null

    cmake -S "$SRC_DIR/spirv-cross" -B "$DEPS_WORK/spvc" "${CMAKE_COMMON[@]}" \
        -DSPIRV_CROSS_CLI=OFF -DSPIRV_CROSS_ENABLE_TESTS=OFF -DSPIRV_CROSS_SHARED=OFF > "$APPLE_DIR/deps-ios-spvc.log"
    cmake --build "$DEPS_WORK/spvc" >> "$APPLE_DIR/deps-ios-spvc.log"
    cmake --install "$DEPS_WORK/spvc" > /dev/null

    say "Building iOS FFmpeg (minimal static audio/bink codecs)..."
    mkdir -p "$DEPS_WORK/ffmpeg"
    (
        cd "$DEPS_WORK/ffmpeg"
        "$SRC_DIR/ffmpeg-9.0.2/configure" \
            --prefix="$PREFIX" \
            --enable-cross-compile \
            --target-os=darwin \
            --arch=aarch64 \
            --cc="$(xcrun --sdk iphoneos -f clang)" \
            --sysroot="$(xcrun --sdk iphoneos --show-sdk-path)" \
            --extra-cflags="-arch arm64 -miphoneos-version-min=17.0" \
            --extra-ldflags="-arch arm64 -miphoneos-version-min=17.0" \
            --enable-static --disable-shared --disable-programs --disable-doc --disable-everything \
            --disable-network --disable-autodetect --enable-avcodec --enable-avformat --enable-avutil \
            --enable-swscale --enable-decoder=mp3,mp3float,bink,binkaudio_rdft,binkaudio_dct \
            --enable-parser=mpegaudio --enable-demuxer=bink,mp3 --enable-protocol=file --disable-asm \
            > "$APPLE_DIR/deps-ios-ffmpeg.log"
        make -j"$(sysctl -n hw.ncpu)" >> "$APPLE_DIR/deps-ios-ffmpeg.log"
        make install > /dev/null
    )
    sed -i '' -E 's/-framework ([A-Za-z]+)/-Wl,-framework,\1/g' "$PREFIX/lib/pkgconfig/"*.pc

    printf '%s\n' "$DEPS_STAMP" > "$PREFIX/.maciv-deps"
else
    # Ensure LLVM Demangle headers and source directory exist even on cached runs
    for h in Demangle.h DemangleConfig.h ItaniumDemangle.h ItaniumNodes.def MicrosoftDemangle.h MicrosoftDemangleNodes.h StringViewExtras.h Utility.h; do
        [ -f "$LLVM_ROOT/include/llvm/Demangle/$h" ] || curl -fsSL -o "$LLVM_ROOT/include/llvm/Demangle/$h" \
            "https://raw.githubusercontent.com/llvm/llvm-project/llvmorg-22.1.8/llvm/include/llvm/Demangle/$h"
    done
    if [ ! -d "$SRC_DIR/llvm-demangle" ]; then
        mkdir -p "$SRC_DIR/llvm-demangle"
        for f in Demangle.cpp DLangDemangle.cpp ItaniumDemangle.cpp MicrosoftDemangle.cpp MicrosoftDemangleNodes.cpp RustDemangle.cpp; do
            curl -fsSL -o "$SRC_DIR/llvm-demangle/$f" \
                "https://raw.githubusercontent.com/llvm/llvm-project/llvmorg-22.1.8/llvm/lib/Demangle/$f"
        done
    fi
fi

# ---------------------------------------------------------------------------
# 4. Sync macIV-patched kit files & apply iOS-specific patches
# ---------------------------------------------------------------------------
say "Syncing macIV compatibility patches and configuring iOS build..."
cp -R "$KIT_DIR/src/." "$REPO_DIR/src/"
cp -R "$KIT_DIR/manifest/." "$REPO_DIR/manifest/"
cp -R "$KIT_DIR/symbols/." "$REPO_DIR/symbols/"
cp "$KIT_DIR/tools/x86n.py" "$REPO_DIR/tools/x86n.py"

python3 - "$REPO_DIR" << 'EOF'
import os, sys

repo = sys.argv[1]

# 1) Disable screen touch HUD & add Bundle/GameData fallback + GPU heap limit in main.cpp
main_p = os.path.join(repo, "src", "main.cpp")
with open(main_p, "r") as f:
    c = f.read()

old_gd = '    game_dir = docs + "/game";\n    chdir(docs.c_str());'
new_gd = '''    game_dir = docs + "/game";
    {
      struct stat bst;
      if (stat((game_dir + "/GTAIV.exe").c_str(), &bst) != 0) {
        if (CFURLRef bu = CFBundleCopyBundleURL(CFBundleGetMainBundle())) {
          char bpath[4096];
          if (CFURLGetFileSystemRepresentation(bu, true, reinterpret_cast<UInt8*>(bpath), sizeof(bpath))) {
            std::string bundled = std::string(bpath) + "/GameData";
            if (stat((bundled + "/GTAIV.exe").c_str(), &bst) == 0) game_dir = bundled;
          }
          CFRelease(bu);
        }
      }
    }
    chdir(docs.c_str());'''
if "bundled + \"/GameData\"" not in c:
    assert old_gd in c, "main.cpp: expected iOS game_dir marker not found"
    c = c.replace(old_gd, new_gd, 1)

if 'GTAIV_GPU_HEAP_MB' not in c.split('RunIosLauncher')[0].split('#if GTAIV_IOS')[1]:
    c = c.replace('  RunIosLauncher(&launcher_args);',
                  '  setenv("GTAIV_GPU_HEAP_MB", "256", 0);\n  RunIosLauncher(&launcher_args);', 1)

c = c.replace('  GtaivTouchStart();', '  setenv("GTAIV_TOUCH", "0", 1);  // macIV: controller or keyboard/mouse only')
with open(main_p, "w") as f:
    f.write(c)

# 2) Default kTouchKey to @NO in launcher_options.h
opts_p = os.path.join(repo, "src", "launcher_options.h")
with open(opts_p, "r") as f:
    c = f.read()
c = c.replace("kTouchKey : @YES", "kTouchKey : @NO")
with open(opts_p, "w") as f:
    f.write(c)

# 3) Remove Touch controls toggle from iOS launcher UI
lios_p = os.path.join(repo, "src", "launcher_ios.mm")
with open(lios_p, "r") as f:
    c = f.read()
c = c.replace('@[ @"Touch controls (hidden with a controller)", kTouchKey ], ', '')
with open(lios_p, "w") as f:
    f.write(c)

# 4) Guard reactiveMaskTextureUsage in rt_denoise.mm for Xcode SDKs < 27 (upstream #107)
denoise_p = os.path.join(repo, "vendor", "x86recomp", "src", "runtime", "gfx", "rt_denoise.mm")
if os.path.isfile(denoise_p):
    with open(denoise_p, "r") as f:
        c = f.read()
    old_rt = '''    if (@available(macOS 27.0, iOS 27.0, tvOS 27.0, *))
      reactive_usage = sc.reactiveMaskTextureUsage;
    else
      reactive_usage = sc.reactiveTextureUsage;'''
    new_rt = '''#if (defined(__MAC_27_0) && __MAC_OS_X_VERSION_MAX_ALLOWED >= 270000) || \\
    (defined(__IPHONE_27_0) && __IPHONE_OS_VERSION_MAX_ALLOWED >= 270000)
    if (@available(macOS 27.0, iOS 27.0, tvOS 27.0, *))
      reactive_usage = sc.reactiveMaskTextureUsage;
    else
      reactive_usage = sc.reactiveTextureUsage;
#else
    reactive_usage = sc.reactiveTextureUsage;
#endif'''
    if old_rt in c:
        c = c.replace(old_rt, new_rt, 1)
        with open(denoise_p, "w") as f:
            f.write(c)

# 5) Wire src/asi_runtime.cpp into CMakeLists.txt if ASI mods are enabled
cm_p = os.path.join(repo, "CMakeLists.txt")
with open(cm_p, "r") as f:
    c = f.read()
has_asi = os.path.isfile(os.path.join(repo, "src", "asi_runtime.cpp"))
asi_line = "  target_sources(gtaiv PRIVATE src/asi_runtime.cpp)\n"
if has_asi and "src/asi_runtime.cpp" not in c:
    marker = "  target_sources(gtaiv PRIVATE src/achievements.cpp src/achievement_runtime.cpp)\n"
    assert marker in c, "CMakeLists.txt: target_sources marker not found"
    c = c.replace(marker, marker + asi_line, 1)
elif not has_asi and asi_line in c:
    c = c.replace(asi_line, "")
with open(cm_p, "w") as f:
    f.write(c)
EOF

# ---------------------------------------------------------------------------
# 5. Lift GTAIV.exe (+ ASI mods) to C++ for iOS compilation
# ---------------------------------------------------------------------------
EXE_FILE="${PATCHED_EXE:-$ASSET_SRC/GTAIV.exe}"
KIT_PATCH_STAMP="$(cat "$KIT_DIR/manifest/gtaiv.manifest" "$KIT_DIR/src/language.cpp" "$KIT_DIR/src/community_fixes.cpp" "$KIT_DIR/src/korean_patch.inc" 2>/dev/null | shasum -a 256 | awk '{print $1}')"
LIFT_STAMP="${BUILDER_SHA256}:${ASI_STAMP}:${KIT_PATCH_STAMP}:$(shasum -a 256 "$EXE_FILE" | awk '{print $1}')"
GEN_DIR="$REPO_DIR/generated"

if [ "$(cat "$GEN_DIR/.maciv-lift" 2>/dev/null || echo "")" != "$LIFT_STAMP" ]; then
    say "Translating GTAIV.exe x86 instructions for iOS arm64..."
    rm -rf "$GEN_DIR"
    mkdir -p "$GEN_DIR/native"

    MAC_WORK="/tmp/maciv_builder/work"
    if [ -d "$MAC_WORK/generated" ] \
        && [ "$(cat "$MAC_WORK/.macIV-kit" 2>/dev/null || echo none)" = "$BUILDER_SHA256" ] \
        && [ "$(cat "$MAC_WORK/.macIV-asi" 2>/dev/null || echo none)" = "$ASI_STAMP" ] \
        && [ "$(cat "$MAC_WORK/.macIV-patch" 2>/dev/null || echo none)" = "$KIT_PATCH_STAMP" ]; then
        cp "$MAC_WORK/generated"/gen_*.cpp "$GEN_DIR/"
    else
        EXTRA_LIFT=()
        if [ -s "$KIT_DIR/asi/lift.args" ]; then
            while IFS= read -r line || [ -n "$line" ]; do
                [ -n "$line" ] && EXTRA_LIFT+=("$line")
            done < "$KIT_DIR/asi/lift.args"
        fi
        LIFT_BIN="$KIT_DIR/bin/recomp_lift"
        [ -x "$KIT_DIR/bin/recomp_lift.real" ] && LIFT_BIN="$KIT_DIR/bin/recomp_lift.real"
        DYLD_LIBRARY_PATH="$BUILDER_APP/Contents/Resources/kit/app/Liberty Pro Max.app/Contents/Frameworks:${DYLD_LIBRARY_PATH:-}" \
            "$LIFT_BIN" --exe "$EXE_FILE" --symbols "$REPO_DIR/symbols/gtaiv" \
            --manifest "$REPO_DIR/manifest/gtaiv.manifest" --out "$GEN_DIR" ${EXTRA_LIFT[@]+"${EXTRA_LIFT[@]}"}
    fi

    export GTAIV_EXE="$EXE_FILE"
    if [ -x /opt/homebrew/opt/llvm@22/bin/llvm-objdump ]; then
        export OBJDUMP=/opt/homebrew/opt/llvm@22/bin/llvm-objdump
    else
        export OBJDUMP="$(xcrun -f objdump)"
    fi
    while read -r start last name; do
        [ -n "$start" ] || continue
        printf '%s %08X %s\n' "$start" $((0x$last + 1)) "$name"
    done < "$REPO_DIR/manifest/native.list" | \
        xargs -P "$(sysctl -n hw.perflevel0.physicalcpu 2>/dev/null || echo 4)" -L 1 sh -c \
            'python3 "$0/tools/x86n.py" "$1" "$2" "$3" > "$0/generated/native/$1.inc"' "$REPO_DIR"

    printf '%s\n' "$LIFT_STAMP" > "$GEN_DIR/.maciv-lift"
fi

# ---------------------------------------------------------------------------
# 6. Cross-compile for iPhoneOS (arm64, iOS 17.0+)
# ---------------------------------------------------------------------------
say "Compiling Grand Theft Auto IV for iPhone & iPad (arm64, iOS 17.0+)..."
PKG_CONFIG_LIBDIR="$PREFIX/lib/pkgconfig" \
PKG_CONFIG_SYSROOT_DIR="" \
cmake -S "$REPO_DIR" -B "$BUILD_IOS" -G Ninja \
    -DCMAKE_BUILD_TYPE=RelWithDebInfo \
    -DCMAKE_C_COMPILER=clang \
    -DCMAKE_CXX_COMPILER=clang++ \
    -DCMAKE_SYSTEM_NAME=iOS \
    -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=17.0 \
    -DCMAKE_FIND_ROOT_PATH="$PREFIX" \
    -DCMAKE_PREFIX_PATH="$PREFIX" \
    -DRECOMP_LLVM_DEMANGLE_SRC="$SRC_DIR/llvm-demangle" \
    -DRECOMP_LLVM_ROOT="$LLVM_ROOT" \
    -DRECOMP_GLSLANG="$(command -v glslangValidator)" \
    -DRECOMP_SPIRV_CROSS="$(command -v spirv-cross)" \
    -DRECOMP_LTO=ON \
    -DRECOMP_SSE_HOST=ON \
    -DRECOMP_HOST_CPU=apple-m1 > "$APPLE_DIR/cmake-ios.log"

cmake --build "$BUILD_IOS" > "$APPLE_DIR/build-ios.log" 2>&1 || {
    tail -n 40 "$APPLE_DIR/build-ios.log" >&2
    die "iOS build failed (full log: $APPLE_DIR/build-ios.log)"
}

# ---------------------------------------------------------------------------
# 7. Package .ipa bundle (Payload/Grand Theft Auto IV.app)
# ---------------------------------------------------------------------------
say "Packaging $APP_NAME.ipa..."
STAGE="$IOS_DIR/stage"
rm -rf "$STAGE"
APP_OUT="$STAGE/Payload/$APP_NAME.app"
mkdir -p "$APP_OUT/Frameworks"

cp -R "$BUILD_IOS/gtaiv.app/." "$APP_OUT/"
rm -rf "$APP_OUT/Frameworks"
mkdir -p "$APP_OUT/Frameworks"
cp -f "$BUILD_IOS/x86recomp/"librecomp_*.dylib "$PREFIX/lib/libSDL3.0.dylib" "$APP_OUT/Frameworks/"

# Verify all binaries and dylibs target iOS
for bin in "$APP_OUT/gtaiv" "$APP_OUT/Frameworks/"*.dylib; do
    plat="$(vtool -show-build "$bin" | awk '/platform/ {print $2; exit}')"
    [ "$plat" = "IOS" ] || die "$bin built for $plat, expected IOS"
done

# Build iOS app icon (1024x1024) from macIV icon
ICNS_SRC=""
if [ -n "${SCRIPT_DIR:-}" ] && [ -f "$SCRIPT_DIR/src/macIV.icns" ]; then
    ICNS_SRC="$SCRIPT_DIR/src/macIV.icns"
else
    ICNS_SRC="$IOS_DIR/macIV.icns"
    [ -f "$ICNS_SRC" ] || curl -fsSL "https://raw.githubusercontent.com/tanmayisdumb/macIV/main/src/macIV.icns" -o "$ICNS_SRC" 2>/dev/null || true
fi

if [ -f "$ICNS_SRC" ]; then
    ICON_DIR="$IOS_DIR/icons"
    rm -rf "$ICON_DIR"
    mkdir -p "$ICON_DIR/Assets.xcassets/AppIcon.appiconset"
    sips -s format png -z 1024 1024 "$ICNS_SRC" --out "$ICON_DIR/icon1024.png" >/dev/null
    cp "$ICON_DIR/icon1024.png" "$APP_OUT/LauncherLogo.png"
    cp "$ICON_DIR/icon1024.png" "$ICON_DIR/Assets.xcassets/AppIcon.appiconset/icon1024.png"
    cat > "$ICON_DIR/Assets.xcassets/Contents.json" << 'JSON'
{"info":{"author":"xcode","version":1}}
JSON
    cat > "$ICON_DIR/Assets.xcassets/AppIcon.appiconset/Contents.json" << 'JSON'
{"images":[{"filename":"icon1024.png","idiom":"universal","platform":"ios","size":"1024x1024"}],"info":{"author":"xcode","version":1}}
JSON
    xcrun actool "$ICON_DIR/Assets.xcassets" --compile "$APP_OUT" --platform iphoneos \
        --minimum-deployment-target 17.0 --app-icon AppIcon --target-device iphone \
        --target-device ipad --output-partial-info-plist "$ICON_DIR/partial.plist" \
        --errors --warnings > "$ICON_DIR/actool.log" 2>&1 || true
    if [ -f "$ICON_DIR/partial.plist" ]; then
        /usr/libexec/PlistBuddy -c "Merge $ICON_DIR/partial.plist" "$APP_OUT/Info.plist" >/dev/null || true
    fi
fi

/usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName $APP_NAME" "$APP_OUT/Info.plist" 2>/dev/null || true
/usr/libexec/PlistBuddy -c "Set :CFBundleName $APP_NAME" "$APP_OUT/Info.plist" 2>/dev/null || true
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier io.github.awis13.liberty-pro-max" "$APP_OUT/Info.plist" 2>/dev/null || true

# Optionally embed game assets inside Payload/Grand Theft Auto IV.app/GameData
if [ "$IPA_WITH_DATA" = "yes" ]; then
    say "Baking game files into .ipa bundle (GameData/)..."
    GDATA_IOS="$APP_OUT/GameData"
    mkdir -p "$GDATA_IOS"
    cp -R "$ASSET_SRC/." "$GDATA_IOS/"
    for ep in TLAD TBoGT update; do
        if [ ! -d "$GDATA_IOS/$ep" ]; then
            if [ -d "$ASSET_SRC/../$ep" ]; then
                cp -R "$ASSET_SRC/../$ep" "$GDATA_IOS/$ep"
            elif [ -d "$ASSET_SRC/../../depot_12212/$ep" ]; then
                cp -R "$ASSET_SRC/../../depot_12212/$ep" "$GDATA_IOS/$ep"
            elif [ -d "$ASSET_SRC/../depot_12212/$ep" ]; then
                cp -R "$ASSET_SRC/../depot_12212/$ep" "$GDATA_IOS/$ep"
            fi
        fi
    done
    if [ -n "${PATCHED_EXE:-}" ] && [ -f "$PATCHED_EXE" ]; then
        cp "$PATCHED_EXE" "$GDATA_IOS/GTAIV.exe"
    fi
    if [ "$ASI_STAMP" != "none" ] && [ -d "${ASI_OUT:-}/gamedata" ]; then
        cp -R "$ASI_OUT/gamedata/." "$GDATA_IOS/"
    fi
    if [ ! -f "$GDATA_IOS/commandline.txt" ]; then
        printf '%s\n' "-norestrictions" "-nomemrestrict" "-availablevidmem 2047" > "$GDATA_IOS/commandline.txt"
    fi
elif [ -n "${PATCHED_EXE:-}" ] && [ -f "$PATCHED_EXE" ]; then
    mkdir -p "$DL/GTAIV_1.0.8.0_for_iOS"
    cp "$PATCHED_EXE" "$DL/GTAIV_1.0.8.0_for_iOS/GTAIV.exe"
fi

# Clean dot files & ad-hoc sign frameworks/app with iOS memory entitlements
find "$STAGE" -name "._*" -delete 2>/dev/null || true
xattr -cr "$STAGE" 2>/dev/null || true
for fw in "$APP_OUT/Frameworks/"*.dylib; do
    codesign --force --sign - --timestamp=none "$fw" >/dev/null 2>&1 || true
done
ENT_IOS="$IOS_DIR/entitlements.plist"
cp "$REPO_DIR/port/ios/LibertyProMax.entitlements" "$ENT_IOS"
for k in get-task-allow com.apple.developer.icloud-container-identifiers com.apple.developer.icloud-services com.apple.developer.ubiquity-container-identifiers; do
    /usr/libexec/PlistBuddy -c "Delete :$k" "$ENT_IOS" >/dev/null 2>&1 || true
done
codesign --force --sign - --entitlements "$ENT_IOS" --timestamp=none "$APP_OUT" >/dev/null 2>&1 || true

IPA_OUT="$DL/$APP_NAME.ipa"
mkdir -p "$DL"
rm -f "$IPA_OUT"
(cd "$STAGE" && COPYFILE_DISABLE=1 zip -qry "$IPA_OUT" Payload -x "*.DS_Store")

echo "✔ Exported $IPA_OUT ($(du -sh "$IPA_OUT" | awk '{print $1}'))"
