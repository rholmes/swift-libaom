// swift-tools-version: 6.1
// The swift-tools-version declares the minimum version of Swift required to build this package.
import PackageDescription

let package = Package(
  name: "swift-libaom",
  platforms: [.iOS(.v13), .macOS(.v11), .macCatalyst(.v14), .tvOS(.v13)],
  products: [
    .library(name: "libaom", targets: ["Clibaom"])
  ],
  targets: [
    .binaryTarget(
      name: "libaomBinary",
      path: "Sources/libaom.xcframework"
    ),
    .target(
      name: "Clibaom",
      dependencies: ["libaomBinary"],
      publicHeadersPath: "include"
    ),
  ]
)
