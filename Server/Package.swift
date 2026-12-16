// swift-tools-version: 5.10
import PackageDescription

let package = Package(
  name: "Transport", platforms: [.macOS("15.0")],
  products: [.library(name: "Transport", type: .static, targets: ["Transport"])],
  dependencies: [.package(url: "https://github.com/apple/swift-nio.git", from: "2.85.0")],
  targets: [
    .target(
      name: "Transport",
      dependencies: [
        .product(name: "NIOPosix", package: "swift-nio"),
        .product(name: "NIOHTTP1", package: "swift-nio"),
        .product(name: "NIOWebSocket", package: "swift-nio"),
      ])
  ]
)
