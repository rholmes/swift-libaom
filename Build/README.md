# libaom (AV1) XCFramework for Apple Platforms

This repository contains a Bash script that builds a **static `libaom.xcframework`** for Apple platforms and installs the matching public headers into a **SwiftPM C shim**. The output is intended for **production** AVIF encode/decode on iOS, macOS, Mac Catalyst, and tvOS.

The build prioritizes **reliability, repeatability, performance and size**. It pins the libaom source tag, disables tests/tools/examples/docs, enables high bit-depth, and strips symbols at the archive level.

---

## Supported platforms & minimum versions

| Platform        | Architectures           | Minimum OS |
|----------------|--------------------------|------------|
| iOS (device)   | arm64                    | 13.0       |
| iOS Simulator  | arm64, x86_64            | 13.0       |
| macOS          | arm64, x86_64            | 11.0       |
| Mac Catalyst   | arm64, x86_64            | iOS 14.0†  |
| tvOS (device)  | arm64                    | 13.0       |
| tvOS Simulator | arm64, x86_64            | 13.0       |

† Catalyst object files encode the **iOS** minimum (14.0). Declare **`.macOS(.v11)`** in your package manifest to enforce macOS 11 at the package level.

---

## What the script produces

- `build-aom/out/libaom.xcframework` (sliced for all platforms above)
- Staged public headers at `build-aom/out/headers/include/aom/`
- **SwiftPM integration (auto):**
  - Copies the XCFramework to `Sources/` (configurable)
  - Copies the public headers to `Sources/Clibaom/include/aom/`

> A module map is not required. SwiftPM will auto-generate a module map for the C shim target (`Sources/Clibaom/`).

---

## Prerequisites

- macOS **15.6** (or compatible)
- Xcode (latest) with iOS, macOS, tvOS SDKs
- Command Line Tools: `xcode-select --install`
- **Homebrew** package manager
- **CMake** and **Ninja**:
  ```bash
  brew install cmake ninja
  ```
- **NASM** *(optional but recommended on macOS x86_64)*:
  ```bash
  brew install nasm
  ```
- **Perl**: the macOS system Perl is sufficient (no extra install required)

> `ccache` is **not required**. The script does **not** enable it by default and will not warn unless you explicitly set `ENABLE_CCACHE=1`.

---

## Repository layout (expected)

```
YourPackage/
├─ Package.swift
├─ Sources/
│  ├─ libaom.xcframework  # static framework (installed by the script)
│  └─ Clibaom/
│     └─ include/
│        └─ aom/          # headers (installed by the script)
└─ Build/
   └─ build-libaom-xcframework.sh
```

> By default, the script anchors paths from its own directory (assumed to be `Build/`).

---

## Usage

From the repository root (or anywhere), run the script:

```bash
cd Build
chmod +x build-libaom-xcframework.sh
./build-libaom-xcframework.sh
```

On success, you’ll have:

- `build-aom/out/libaom.xcframework` and per-slice archives
- `Sources/Clibaom/include/aom/` populated with headers
- `Sources/libaom.xcframework/` (if you kept the default copy-on-build behavior)

### Environment toggles

You can override these variables inline, e.g. `VAR=value ./build-libaom-xcframework.sh`:

| Variable              | Default | Description |
|-----------------------|---------|-------------|
| `AOM_TAG`             | `v3.13.1` | libaom release tag to build |
| `STRIP_LIBS`          | `1`     | Strip symbols **at the archive level** for size (safe with NASM objects) |
| `USE_THIN_LTO`        | `0`     | Add `-flto=thin` to C/C++ flags (smaller code; your app’s link may take longer) |
| `ENABLE_CCACHE`       | `0`     | Pass `-DENABLE_CCACHE=1` to CMake (requires `ccache` installed) |
| `SPM_FRAMEWORK_DEST`  | `<pkg>/Sources` | Where to copy the built `.xcframework` |
| `SPM_HEADERS_DEST`    | `<pkg>/Sources/Clibaom/include/aom` | Where to copy public headers |
| `COPY_TO_SPM`         | `1`     | Copy XCFramework + headers into `Sources/` automatically |

### Notes on CPU/ASM selection

- **High bit-depth** is **enabled** for all slices (`-DCONFIG_AV1_HIGHBITDEPTH=1`).  
- NASM is enabled **only** where it reliably produces **Mach-O** objects:
  - **macOS x86_64**: NASM **ON** (forced `macho64`)
  - **iOS/tvOS Simulator x86_64**: **generic** CPU (NASM **OFF**)
  - **Catalyst x86_64**: **generic** CPU (NASM **OFF**)
  - **All arm64 slices**: rely on NEON intrinsics (no NASM needed)

This avoids the “ELF inside archive” problem on non-Darwin targets used by Apple SDKs.

---

## SwiftPM: binary target + C shim

**Package.swift** excerpt (example):

```swift
// swift-tools-version:5.9
import PackageDescription

let package = Package(
  name: "swift-libaom",
  platforms: [
    .iOS(.v13),
    .macOS(.v11),
    .macCatalyst(.v14),
    .tvOS(.v13)
  ],
  products: [
    .library(name: "libaom", targets: ["Clibaom"])
  ],
  targets: [
    .target(
      name: "Clibaom",
      dependencies: ["libaomBinary"],
      publicHeadersPath: "include"
    ),
    .binaryTarget(
      name: "libaomBinary",
      path: "Sources/libaom.xcframework"
    )
  ]
)
```

**C shim target** (in `Sources/Clibaom/`):

Swift usage example:
```swift
import Clibaom

print(String(cString: aom_codec_build_config()))
```

---

## Validation & sanity checks

### Check for high bit-depth in the built library
```bash
strings build-aom/out/fat/macos/libaom.a | grep -m1 CONFIG_AV1_HIGHBITDEPTH
# Expect: CONFIG_AV1_HIGHBITDEPTH=1 in the captured CMake string
```

### Ensure there are no stray ELF objects
```bash
find build-aom/out -name 'libaom.a' -print0 | while IFS= read -r -d '' a; do
  echo "Scanning: $a"
  tmpdir=$(mktemp -d); (cd "$tmpdir" && ar -x "$a" && file * | grep ELF || true; rm -rf "$tmpdir")
done
# No output == good (all Mach-O)
```

### Inspect a fat archive (remember: `ar` can’t read fat)
```bash
lipo -info build-aom/out/fat/ios-sim/libaom.a
lipo -thin arm64 build-aom/out/fat/macos/libaom.a -output /tmp/lib_arm64.a
ar -t /tmp/lib_arm64.a | head
```

---

## Troubleshooting

**`Unknown header: 0x464c457f` during `-create-xcframework`**  
An archive contains **ELF** objects (common if NASM is used where the target system isn’t “Darwin”). The script avoids this by default: simulator & Catalyst x86_64 slices use `AOM_TARGET_CPU=generic` (no NASM). If you re-enable NASM on those targets, you may reintroduce ELF and hit this error.

**`ar: is a fat file` when inspecting**  
`ar` can’t operate on multi-arch archives. Use `lipo -thin <arch>` first, then `ar -t` / `ar -x` on the thin archive.

**`Cannot find ccache, ENABLE_CCACHE ignored`**  
We default `ENABLE_CCACHE=0`. If you set it to 1 without installing ccache, you’ll see this warning. Either install `ccache` (`brew install ccache`) or keep `ENABLE_CCACHE=0`.

**Symbol strip issues**  
Stripping **individual objects** can corrupt NASM-produced `.o` files. This script strips at the **archive** level only—safe for all slices. If you need unstripped libs, set `STRIP_LIBS=0`.

**`ranlib: not allowed in a library with multiple architectures`**  
Don’t run `ranlib` on fat (universal) archives. The script only `ranlib`s single-arch outputs.

**Link-time increases with LTO**  
`USE_THIN_LTO=1` adds `-flto=thin` to the library build. Your **app** link may take longer. If you don’t need the size win, leave it off.

---

## Rebuilding and publishing

1. Re-run the script when updating `AOM_TAG` or toggles.  
2. Verify sizes and configuration (sanity checks above).  
3. Commit the updated `Sources/libaom.xcframework` and `Sources/Clibaom/include/aom` alongside the updated `Package.swift`.  
4. Tag your package release as needed.

---

## License

`libaom` is licensed under the Alliance for Open Media license. See the upstream project for details. This repository contains only build tooling and integration scaffolding.
