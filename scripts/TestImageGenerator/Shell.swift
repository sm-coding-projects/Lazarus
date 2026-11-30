import Foundation

struct GeneratorError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

func warn(_ message: String) {
    FileHandle.standardError.write(Data("warning: \(message)\n".utf8))
}

func step(_ message: String) {
    print("==> \(message)")
}

/// Runs a tool and returns stdout. Throws with stderr on a non-zero exit.
@discardableResult
func run(_ tool: String, _ args: [String]) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: tool)
    process.arguments = args
    let out = Pipe(), err = Pipe()
    process.standardOutput = out
    process.standardError = err
    try process.run()
    let stdout = out.fileHandleForReading.readDataToEndOfFile()
    let stderr = err.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw GeneratorError("\(tool) \(args.joined(separator: " ")) failed (\(process.terminationStatus)): "
            + (String(data: stderr, encoding: .utf8) ?? ""))
    }
    return String(data: stdout, encoding: .utf8) ?? ""
}

func which(_ name: String) -> String? {
    for dir in ["/sbin", "/usr/sbin", "/usr/bin", "/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin", "/usr/local/sbin"] {
        let path = "\(dir)/\(name)"
        if FileManager.default.isExecutableFile(atPath: path) { return path }
    }
    return nil
}

/// Thin wrapper over `hdiutil` for raw (headerless) images, which can be read directly as a block
/// device at offset 0. `hdiutil attach` prints a deprecation warning on newer macOS, but still
/// works on every version CI uses.
enum DiskImage {
    static let rawClass = "diskimage-class=CRawDiskImage"

    static func create(_ url: URL, megabytes: Int) throws {
        try? FileManager.default.removeItem(at: url)
        try run("/usr/sbin/mkfile", ["-n", "\(megabytes)m", url.path])
    }

    /// Attaches without mounting and returns the whole-disk device, e.g. "/dev/disk12".
    static func attachUnmounted(_ url: URL) throws -> String {
        let out = try run("/usr/bin/hdiutil", ["attach", "-imagekey", rawClass, "-nomount", "-noverify", url.path])
        guard let dev = out.split(separator: "\n").first?.split(separator: " ", omittingEmptySubsequences: true).first,
              dev.hasPrefix("/dev/disk")
        else { throw GeneratorError("Couldn't parse hdiutil output: \(out)") }
        return String(dev).trimmingCharacters(in: .whitespaces)
    }

    static func attachMounted(_ url: URL, at mountPoint: URL) throws {
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
        try run("/usr/bin/hdiutil", ["attach", "-imagekey", rawClass, "-nobrowse", "-noverify",
                                     "-mountpoint", mountPoint.path, url.path])
    }

    static func detach(_ deviceOrMountPoint: String) throws {
        // Retry: Spotlight/fseventsd may briefly hold the volume busy.
        for attempt in 0..<5 {
            do {
                try run("/usr/bin/hdiutil", ["detach", deviceOrMountPoint] + (attempt >= 3 ? ["-force"] : []))
                return
            } catch where attempt < 4 {
                usleep(500_000)
            }
        }
    }
}
