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
        .testTarget(name: "DiskAccessTests", dependencies: ["DiskAccess"]),
        .testTarget(name: "LazarusCoreTests", dependencies: ["LazarusCore", "DiskAccess"]),
    ]
)
