// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LazarusKit",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "DiskAccess", targets: ["DiskAccess"]),
        .library(name: "LazarusCore", targets: ["LazarusCore"]),
        .library(name: "CarvingEngine", targets: ["CarvingEngine"]),
        .library(name: "RecoveryWriter", targets: ["RecoveryWriter"]),
        .library(name: "FilesystemParsers", targets: ["FilesystemParsers"]),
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
            dependencies: ["DiskAccess"],
            linkerSettings: [.linkedFramework("Security"), .linkedLibrary("sqlite3")]
        ),
        .target(name: "CarvingEngine", dependencies: ["LazarusCore", "DiskAccess"]),
        .target(name: "RecoveryWriter", dependencies: ["LazarusCore", "DiskAccess"]),
        .target(name: "FilesystemParsers", dependencies: ["LazarusCore", "DiskAccess"]),
        // Test-only helpers: manifest types, locating the generated sample images, in-memory devices.
        .target(name: "LazarusTestSupport", dependencies: ["DiskAccess"]),
        .testTarget(name: "DiskAccessTests", dependencies: ["DiskAccess", "LazarusTestSupport"]),
        .testTarget(name: "CarvingEngineTests", dependencies: ["CarvingEngine", "LazarusCore", "DiskAccess", "LazarusTestSupport"]),
        .testTarget(name: "RecoveryWriterTests", dependencies: ["RecoveryWriter", "CarvingEngine", "LazarusCore", "DiskAccess", "LazarusTestSupport"]),
        .testTarget(name: "FilesystemParsersTests", dependencies: ["FilesystemParsers", "RecoveryWriter", "LazarusCore", "DiskAccess", "LazarusTestSupport"]),
        .testTarget(name: "LazarusCoreTests", dependencies: ["LazarusCore", "DiskAccess", "LazarusTestSupport"]),
    ]
)
