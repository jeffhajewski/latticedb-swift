// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LatticeDB",
    platforms: [
        .macOS(.v13),
        .iOS(.v16),
    ],
    products: [
        .library(
            name: "LatticeDB",
            targets: ["LatticeDB"]
        ),
    ],
    targets: [
        .binaryTarget(
            name: "CLattice",
            path: "Artifacts/LatticeDBCore.xcframework"
        ),
        .target(
            name: "LatticeDB",
            dependencies: ["CLattice"],
            linkerSettings: [
                .linkedLibrary("c"),
            ]
        ),
        .testTarget(
            name: "LatticeDBTests",
            dependencies: ["LatticeDB"]
        ),
    ]
)
