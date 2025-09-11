#!/usr/bin/env bash
set -euo pipefail

# ==============================
# Config (edit as needed)
# ==============================
AOM_TAG="${AOM_TAG:-v3.13.1}"          # libaom release tag (default: v3.13.1 Opaline)
PRODUCT_NAME="${PRODUCT_NAME:-libaom}" # output framework name
BUILD_DIR="${BUILD_DIR:-$(pwd)/build-aom}"
SRC_DIR="${SRC_DIR:-$BUILD_DIR/src}"
OUT_DIR="${OUT_DIR:-$BUILD_DIR/out}"
XC_OUT="${XC_OUT:-$OUT_DIR/$PRODUCT_NAME.xcframework}"
SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" >/dev/null 2>&1 && pwd )"
PACKAGE_ROOT="$( cd "$SCRIPT_DIR/.." >/dev/null 2>&1 && pwd )"
SPM_FRAMEWORK_DEST="${SPM_FRAMEWORK_DEST:-$PACKAGE_ROOT/Sources}"  # xcframework install dir
SPM_HEADERS_DEST="${SPM_HEADERS_DEST:-$PACKAGE_ROOT/Sources/Clibaom/include/aom}"  # shim header install dir

# Deployment targets (as requested)
IOS_MIN=13.0
IOS_SIM_MIN=13.0
MACOS_MIN=11.0
CATALYST_IOS_MIN=14.0   # iOS min encoded into macabi objects
CATALYST_MACOS_MIN=11.0 # enforced at SwiftPM level (cannot be encoded into .o)
TVOS_MIN=13.0
TVOS_SIM_MIN=13.0

# Optional toggles
JOBS="${JOBS:-$(sysctl -n hw.logicalcpu 2>/dev/null || echo 8)}"
USE_THIN_LTO="${USE_THIN_LTO:-0}"    # 1 to enable -flto=thin per-slice (increases app link time)
STRIP_LIBS="${STRIP_LIBS:-1}"        # 1 to strip symbols in .a slices
ENABLE_CCACHE="${ENABLE_CCACHE:-0}"  # 1 to pass -DENABLE_CCACHE=1 where supported
COPY_TO_SPM="${COPY_TO_SPM:-1}"      # 1 to copy the framework and headers to the Swift package

# ==============================
# Preflight
# ==============================
need() { command -v "$1" >/dev/null 2>&1 || { echo "error: missing '$1'"; exit 1; }; }
need git
need cmake
need ninja
need xcodebuild
need perl
# nasm needed for best x86_64 performance (macOS/sim/Catalyst x86_64)
if ! command -v nasm >/dev/null 2>&1; then
  echo "warning: 'nasm' not found; x86_64 builds will fall back to yasm (or disable NASM)."
fi

mkdir -p "$BUILD_DIR" "$SRC_DIR" "$OUT_DIR"

# ==============================
# Fetch libaom (pinned)
# ==============================
if [ ! -d "$SRC_DIR/aom" ]; then
  echo "==> Cloning libaom $AOM_TAG"
  git clone --depth 1 -b "$AOM_TAG" https://aomedia.googlesource.com/aom "$SRC_DIR/aom"
else
  echo "==> Source exists; ensuring tag $AOM_TAG"
  (cd "$SRC_DIR/aom" && git fetch --depth 1 origin "refs/tags/$AOM_TAG":"refs/tags/$AOM_TAG" || true
   cd "$SRC_DIR/aom" && git checkout -f "$AOM_TAG")
fi

# ==============================
# Helpers
# ==============================
CMAKE_COMMON=(
  -G Ninja
  -DCMAKE_BUILD_TYPE=Release
  -DBUILD_SHARED_LIBS=OFF
  -DCONFIG_AV1_DECODER=1
  -DCONFIG_AV1_ENCODER=1
  -DCONFIG_AV1_HIGHBITDEPTH=1
  -DENABLE_TESTS=0
  -DENABLE_TOOLS=0
  -DENABLE_DOCS=0
  -DENABLE_EXAMPLES=0
  -DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY
)

if [[ "$ENABLE_CCACHE" == "1" ]]; then
  CMAKE_COMMON+=(-DENABLE_CCACHE=1)
fi

# Extra compile flags (small + fast). LTO optional.
EXTRA_CFLAGS="-O3 -fvisibility=hidden -ffunction-sections -fdata-sections"
EXTRA_CXXFLAGS="$EXTRA_CFLAGS -fno-exceptions -fno-rtti"
if [[ "$USE_THIN_LTO" == "1" ]]; then
  EXTRA_CFLAGS="$EXTRA_CFLAGS -flto=thin"
  EXTRA_CXXFLAGS="$EXTRA_CXXFLAGS -flto=thin"
fi

# Generate + build one slice
# Args: <platform> <sysroot> <system_name> <arch> <deployment_target> <target_cpu> <out-subdir> [extra-cmake...]
build_slice() {
  local platform="$1"         # ios | ios-sim | macos | maccatalyst | tvos | tvos-sim
  local sysroot="$2"          # iphoneos | iphonesimulator | macosx | appletvos | appletvsimulator
  local sysname="$3"          # iOS | tvOS | Darwin (for macOS) | iOS (for Catalyst)
  local arch="$4"             # arm64 | x86_64
  local dep_target="$5"       # e.g. 13.0 / 11.0 / 14.0
  local aom_cpu="$6"          # arm64 | x86_64 (for AOM_TARGET_CPU)
  local subdir="$7"           # e.g. ios-arm64
  shift 7
  # Always declare as an array, even if empty, to play nice with `set -u` on older bash.
  local -a extra_cmake=()
  if (( $# )); then extra_cmake=("$@"); fi

  local bdir="$BUILD_DIR/build-$subdir"
  local libdir="$OUT_DIR/libs/$platform/$arch"
  mkdir -p "$bdir" "$libdir"

  echo "==> Configure $platform $arch (min ${dep_target})"
  # Build the cmake command in an array to avoid quoting/expansion traps.
  local -a cmake_cmd=(
    cmake -S "$SRC_DIR/aom" -B "$bdir"
    "${CMAKE_COMMON[@]}"
    -DCMAKE_SYSTEM_NAME="$sysname"
    -DCMAKE_OSX_SYSROOT="$sysroot"
    -DCMAKE_OSX_ARCHITECTURES="$arch"
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$dep_target"
    -DAOM_TARGET_CPU="$aom_cpu"
    -DAOM_EXTRA_C_FLAGS="$EXTRA_CFLAGS"
    -DAOM_EXTRA_CXX_FLAGS="$EXTRA_CXXFLAGS"
  )
  if ((${#extra_cmake[@]})); then cmake_cmd+=("${extra_cmake[@]}"); fi
  "${cmake_cmd[@]}"

  echo "==> Build $platform $arch"
  cmake --build "$bdir" --parallel "$JOBS"

  # libaom.a path (Ninja default)
  local libpath="$bdir/libaom.a"
  if [[ ! -f "$libpath" ]]; then
    # fallback search
    libpath="$(find "$bdir" -maxdepth 2 -name 'libaom.a' -print -quit)"
  fi
  [[ -f "$libpath" ]] || { echo "error: libaom.a not found for $platform $arch"; exit 1; }

  # (Optional) try to strip the archive itself (safer for NASM objects).
  mkdir -p "$libdir"
  cp -f "$libpath" "$libdir/libaom.a"
  if [[ "$STRIP_LIBS" == "1" ]]; then
    if ! strip -S -x "$libdir/libaom.a" 2>/dev/null; then
      echo "warning: strip failed on $platform $arch archive; keeping unstripped library"
    fi
    ranlib "$libdir/libaom.a" || true
  fi
}

# Lipo multiple archs into one per-platform fat static (or return the single)
make_fat() {
  local platform="$1"; shift
  local outpath="$OUT_DIR/fat/$platform/libaom.a"
  mkdir -p "$(dirname "$outpath")"

  local inputs=("$@")
  if (( ${#inputs[@]} == 1 )); then
    cp -f "${inputs[0]}" "$outpath"
    # Single-arch archive: safe to ranlib.
    ranlib "$outpath" || true
  else
    # Universal archive: do NOT run ranlib; it expects a single-arch archive.
    xcrun lipo -create -output "$outpath" "${inputs[@]}"
  fi
  echo "$outpath"
}

# Stage public headers (single copy re-used for all slices)
stage_headers() {
  local hdr="$OUT_DIR/headers"
  mkdir -p "$hdr/include/aom"
  rsync -a --delete \
    "$SRC_DIR/aom/aom/"*.h \
    "$hdr/include/aom/"
  echo "$hdr/include"
}

# Copy staged headers into the SwiftPM C shim (Sources/Clibaom/include/aom)
install_headers_into_spm() {
  local staged_include="$1"  # e.g., $OUT_DIR/headers/include
  local src="$staged_include/aom/"
  local dest="$SPM_HEADERS_DEST"
  echo "==> Installing headers into SwiftPM shim: $dest"
  mkdir -p "$dest"
  rsync -a --delete "$src" "$dest/"
}

# Copy xcframework into the SwiftPM target (Sources)
install_framework_into_spm() {
  local src="$XC_OUT"
  local dest="$SPM_FRAMEWORK_DEST"
  echo "==> Installing xcframework into SwiftPM target: $dest"
  mkdir -p "$dest"
  rsync -a --delete "$src" "$dest/"
}

# ==============================
# Build matrix
# ==============================
echo "==> Building slices…"

# iOS (device) arm64
build_slice ios iphoneos iOS arm64 "$IOS_MIN" arm64 "ios-arm64"

# iOS Simulator arm64 + x86_64
build_slice ios-sim iphonesimulator iOS arm64  "$IOS_SIM_MIN" arm64   "iossim-arm64"
# Avoid NASM on simulator x86_64 to prevent ELF objects.
build_slice ios-sim iphonesimulator iOS x86_64 "$IOS_SIM_MIN" generic "iossim-x86_64"

# macOS arm64 + x86_64
build_slice macos macosx Darwin arm64  "$MACOS_MIN" arm64  "macos-arm64"
build_slice macos macosx Darwin x86_64 "$MACOS_MIN" x86_64 "macos-x86_64" -DENABLE_NASM=ON -DCMAKE_ASM_NASM_OBJECT_FORMAT=macho64

# Mac Catalyst arm64 + x86_64
# CMake: build for Catalyst by using CMAKE_SYSTEM_NAME=iOS with sysroot=macosx,
# and set iOS deployment target to 14.0 (macabi). macOS 11 min is enforced in SwiftPM.
build_slice maccatalyst macosx iOS arm64  "$CATALYST_IOS_MIN"  arm64   "maccat-arm64"
build_slice maccatalyst macosx iOS x86_64 "$CATALYST_IOS_MIN"  generic "maccat-x86_64"

# tvOS (device) arm64
build_slice tvos appletvos tvOS arm64 "$TVOS_MIN" arm64 "tvos-arm64"

# tvOS Simulator arm64 + x86_64
build_slice tvos-sim appletvsimulator tvOS arm64  "$TVOS_SIM_MIN" arm64   "tvossim-arm64"
build_slice tvos-sim appletvsimulator tvOS x86_64 "$TVOS_SIM_MIN" generic "tvossim-x86_64"

# ==============================
# Make per-platform fat libs
# ==============================
fat_ios_dev=$(make_fat ios          "$OUT_DIR/libs/ios/arm64/libaom.a")
fat_ios_sim=$(make_fat ios-sim      "$OUT_DIR/libs/ios-sim/arm64/libaom.a" "$OUT_DIR/libs/ios-sim/x86_64/libaom.a")
fat_macos=$(make_fat macos          "$OUT_DIR/libs/macos/arm64/libaom.a" "$OUT_DIR/libs/macos/x86_64/libaom.a")
fat_maccat=$(make_fat maccatalyst   "$OUT_DIR/libs/maccatalyst/arm64/libaom.a" "$OUT_DIR/libs/maccatalyst/x86_64/libaom.a")
fat_tvos=$(make_fat tvos            "$OUT_DIR/libs/tvos/arm64/libaom.a")
fat_tvossim=$(make_fat tvos-sim     "$OUT_DIR/libs/tvos-sim/arm64/libaom.a" "$OUT_DIR/libs/tvos-sim/x86_64/libaom.a")

# ==============================
# Create XCFramework
# ==============================
echo "==> Staging headers"
HEADERS_DIR="$(stage_headers)"

echo "==> Creating $PRODUCT_NAME.xcframework"
rm -rf "$XC_OUT"
xcodebuild -create-xcframework \
  -library "$fat_ios_dev"   -headers "$HEADERS_DIR" \
  -library "$fat_ios_sim"   -headers "$HEADERS_DIR" \
  -library "$fat_macos"     -headers "$HEADERS_DIR" \
  -library "$fat_maccat"    -headers "$HEADERS_DIR" \
  -library "$fat_tvos"      -headers "$HEADERS_DIR" \
  -library "$fat_tvossim"   -headers "$HEADERS_DIR" \
  -output "$XC_OUT"

echo "==> Done: $XC_OUT"

# Optional: install framework and headers into SwiftPM shim
if [[ "$COPY_TO_SPM" == "1" ]]; then
  install_framework_into_spm
  install_headers_into_spm "$HEADERS_DIR"
fi

# Optional: print sizes
echo "==> Slice sizes:"
find "$OUT_DIR/fat" -name 'libaom.a' -print -exec sh -c 'printf "  %s: " "$1"; du -h "$1" | cut -f1' _ {} \;

cat <<EOF

Next steps:

1) Put $PRODUCT_NAME.xcframework into your Swift Package as a binary target.
2) Provide a C shim target with a module.modulemap (do NOT embed it inside the xcframework).
   Example module.modulemap:
     module aom [system] {
       header "aom/aom.h"
       export *
     }

For Catalyst, the object files encode iOS min = ${CATALYST_IOS_MIN}. Set '.macOS(.v${CATALYST_MACOS_MIN})' in Package.swift to enforce macOS 11+ at the package level.

EOF
