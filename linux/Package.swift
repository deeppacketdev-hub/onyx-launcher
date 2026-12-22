// swift-tools-version: 6.0
import PackageDescription

// On Ubuntu: apt install libsecret-1-dev zlib1g-dev. It builds on a Mac too, only without those two.
// The types are internal, so an app needs its own files in the same target.
let linux = TargetDependencyCondition.when(platforms: [.linux])

let package = Package(
    name: "OnyxCore",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "OnyxCore", targets: ["OnyxCore"])
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-crypto.git", exact: "3.15.1"),
        .package(url: "https://github.com/weichsel/ZIPFoundation.git", exact: "0.9.20")
    ],
    targets: [
        .systemLibrary(name: "CLibSecret", pkgConfig: "libsecret-1", providers: [.apt(["libsecret-1-dev"])]),
        // ZIPFoundation already has a module named CZlib, and two of them break the build
        .systemLibrary(name: "COnyxZlib", pkgConfig: "zlib", providers: [.apt(["zlib1g-dev"])]),
        .target(
            name: "OnyxCore",
            dependencies: [
                .target(name: "CLibSecret", condition: linux),
                .target(name: "COnyxZlib", condition: linux),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "ZIPFoundation", package: "ZIPFoundation")
            ]
        ),
        // The tests read the fixtures from the source folder
        .testTarget(name: "OnyxCoreTests", dependencies: ["OnyxCore"], exclude: ["fixtures"])
    ]
)
