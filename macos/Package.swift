// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "VeilScan",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .executable(name: "VeilScan", targets: ["VeilScan"]),
    ],
    targets: [
        .executableTarget(
            name: "VeilScan",
            path: "Sources/VeilScan"
        ),
    ]
)
