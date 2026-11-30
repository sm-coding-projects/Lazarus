import Foundation

/// Finds the images produced by `scripts/make-test-images.sh`.
///
/// Looks in `$LAZARUS_TEST_IMAGES` first, then `<repo>/TestImages/generated`. Tests that need the
/// images use `.enabled(if: TestImages.isAvailable)`, so a fresh checkout still passes `swift test`
/// and simply reports them as skipped.
public enum TestImages {
    public static let directory: URL = {
        if let env = ProcessInfo.processInfo.environment["LAZARUS_TEST_IMAGES"], !env.isEmpty {
            return URL(fileURLWithPath: env, isDirectory: true)
        }
        // This file is Packages/LazarusKit/Sources/LazarusTestSupport/TestImages.swift.
        return URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // LazarusTestSupport
            .deletingLastPathComponent()  // Sources
            .deletingLastPathComponent()  // LazarusKit
            .deletingLastPathComponent()  // Packages
            .deletingLastPathComponent()  // repo root
            .appendingPathComponent("TestImages/generated", isDirectory: true)
    }()

    public static var manifestURL: URL { directory.appendingPathComponent(TestImageManifest.fileName) }

    public static var isAvailable: Bool { FileManager.default.fileExists(atPath: manifestURL.path) }

    /// Decoded once per test process.
    public static let manifest: TestImageManifest? = {
        guard let data = try? Data(contentsOf: manifestURL) else { return nil }
        return try? JSONDecoder().decode(TestImageManifest.self, from: data)
    }()

    public static func url(forImage name: String) -> URL { directory.appendingPathComponent(name) }
    public static func url(forSample name: String) -> URL { directory.appendingPathComponent("samples/\(name)") }

    public static let missingMessage = "Sample images not generated. Run scripts/make-test-images.sh"
}
