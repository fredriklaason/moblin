// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SrtlaHarness",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/apple/swift-collections.git", exact: "1.7.6"),
    ],
    targets: [
        .systemLibrary(name: "libsrt", pkgConfig: "srt", providers: [.brew(["srt"])]),
        .executableTarget(name: "Harness", dependencies: [
            "libsrt",
            .product(name: "Collections", package: "swift-collections"),
        ]),
        .testTarget(name: "HarnessTests", dependencies: ["Harness"]),
    ]
)
