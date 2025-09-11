# swift-libaom
Prebuilt libaom xcframework for iOS, macOS, Mac Catalyst and tvOS

## Usage

Use as a dependency in C code by including the relevant headers (`#include "aom/aom_encoder.h"`), or import as a Swift module with `import Clibaom`.

## Notes
- High bit-depth is enabled for all platforms. 
- NEON optimizations are enabled for all arm64 CPUs (Apple Silicon).
- NASM is enabled only for macOS x86_64 due to limited support for Mach-O on x86.
