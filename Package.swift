// swift-tools-version: 6.0
import Foundation
import PackageDescription

// Automatically populated by `.github/workflows/release.yml` (via `scripts/update_package_manifest.py`)
// when cutting a tagged SwiftPM binary release.
let releaseURL = ""
let releaseChecksum = ""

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
