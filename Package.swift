// swift-tools-version: 6.0
import Foundation
import PackageDescription

// Automatically populated by `.github/workflows/release.yml` (via `scripts/update_package_manifest.py`)
// when cutting a tagged SwiftPM binary release.
let releaseURL = "https://github.com/jeffhajewski/latticedb-swift/releases/download/v0.24.0/LatticeDBCore.xcframework.zip"
let releaseChecksum = "dc2e2004d53c03862d9615bc8e44705eae2b31810ff6a5ef428e062a2ab85a03"

let useLocalXCFramework =
    ProcessInfo.processInfo.environment["LATTICE_LOCAL_XCFRAMEWORK"] == "1"
    || releaseURL.isEmpty
    || releaseChecksum.isEmpty

let clatticeTarget: Target = useLocalXCFramework
    ? .binaryTarget(
        name: "CLattice",
        path: "Artifacts/LatticeDBCore.xcframework"
    )
    : .binaryTarget(
        name: "CLattice",
        url: releaseURL,
        checksum: releaseChecksum
    )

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
        clatticeTarget,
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
