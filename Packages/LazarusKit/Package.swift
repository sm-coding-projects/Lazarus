// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LazarusKit",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "DiskAccess", targets: ["DiskAccess"]),
        .library(name: "LazarusCore", targets: ["LazarusCore"]),
    ],
    targets: [
        .target(
            name: "DiskAccess",
            linkerSettings: [
                .linkedFramework("DiskArbitration"),
                .linkedFramework("IOKit"),
            ]
        ),
        .target(
            name: "LazarusCore",
            linkerSettings: [.linkedFramework("Security")]
        ),
        // Test-only helpers: manifest types and locating the generated sample images.
        .target(name: "LazarusTestSupport"),
        .testTarget(name: "DiskAccessTests", dependencies: ["DiskAccess", "LazarusTestSupport"]),
        .testTarget(name: "LazarusCoreTests", dependencies: ["LazarusCore", "DiskAccess"]),
    ]
)
