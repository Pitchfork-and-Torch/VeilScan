// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "VeilScanCore",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "VeilScanCore", targets: ["VeilScanCore"]),
        .executable(name: "veilscan-swift", targets: ["veilscan-swift"]),
    ],
    targets: [
        .target(name: "VeilScanCore", path: "Sources/VeilScanCore"),
        .executableTarget(
            name: "veilscan-swift",
            dependencies: ["VeilScanCore"],
            path: "Sources/veilscan-swift"
        ),
        .testTarget(
            name: "VeilScanCoreTests",
            dependencies: ["VeilScanCore"],
            path: "Tests/VeilScanCoreTests",
            exclude: ["Fixtures"]
        ),
    ]
)
