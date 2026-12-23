// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "CableCheckCore",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "CableCheckCore", targets: ["CableCheckCore"]),
    ],
    targets: [
        .target(name: "CableCheckCore"),
        .testTarget(name: "CableCheckCoreTests", dependencies: ["CableCheckCore"]),
    ]
)
