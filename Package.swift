// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Onyx",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "Onyx", targets: ["Onyx"])
    ],
    targets: [
        .target(name: "Onyx", path: "Onyx"),
        .testTarget(name: "OnyxTests", dependencies: ["Onyx"], path: "OnyxTests")
    ]
)
