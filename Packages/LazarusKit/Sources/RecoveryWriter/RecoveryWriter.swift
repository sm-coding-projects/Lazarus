import DiskAccess
import Foundation
import LazarusCore

/// Supplies items to recover in batches, so "recover everything matching this filter" works for
/// millions of items without holding them all in memory.
public protocol RecoveryItemSource {
    /// The next batch, or `nil` when there are no more.
    mutating func nextBatch() throws -> [RecoverableItem]?
}

public struct ArrayItemSource: RecoveryItemSource {
    private var items: [RecoverableItem]?
    public init(_ items: [RecoverableItem]) { self.items = items }
    public mutating func nextBatch() throws -> [RecoverableItem]? {
        defer { items = nil }
        return items
    }
}

public struct RecoveryProgress: Equatable, Sendable {
    public var itemsDone: Int
    public var itemsTotal: Int
    public var bytesDone: UInt64
    public var bytesTotal: UInt64
    public var currentName: String?

    public init(itemsDone: Int, itemsTotal: Int, bytesDone: UInt64, bytesTotal: UInt64, currentName: String? = nil) {
        self.itemsDone = itemsDone; self.itemsTotal = itemsTotal; self.bytesDone = bytesDone
        self.bytesTotal = bytesTotal; self.currentName = currentName
    }

    public var fraction: Double {
        bytesTotal > 0 ? min(1, Double(bytesDone) / Double(bytesTotal))
            : itemsTotal > 0 ? Double(itemsDone) / Double(itemsTotal) : 0
    }
}

public struct RecoveredFile: Equatable, Sendable {
    public var name: String
    public var url: URL
    public var size: UInt64
    /// Set when parts of the file couldn't be read and were filled with zeros.
    public var unreadableBytes: UInt64
}

public struct FailedFile: Equatable, Sendable {
    public var name: String
    public var reason: String
}

public struct RecoveryOutcome: Equatable, Sendable {
    public var recovered: [RecoveredFile] = []
    public var failed: [FailedFile] = []
    /// Items never attempted because recovery stopped early.
    public var skipped = 0
    public var wasCancelled = false
    /// Recovery stopped because the source drive was disconnected.
    public var sourceDisconnected = false
    /// Recovery stopped because the destination ran out of space.
    public var destinationFull = false

    public var bytesRecovered: UInt64 { recovered.reduce(0) { $0 + $1.size } }
}

/// Copies found items from the (read-only) source device into a destination folder.
///
/// Layout:
/// - Items with an original path keep it: `<destination>/DCIM/100CANON/IMG_0001.JPG`.
/// - Carved items go in `<destination>/Deep Scan/<Category>/`.
/// - Name clashes get " (2)", " (3)" and so on; existing files are never overwritten.
///
/// Names and paths come from the scanned disk, so they're untrusted. Every component is
/// sanitised: no "..", no "/" or ":", no control characters, at most 255 bytes. Files are created
/// with `O_EXCL | O_NOFOLLOW`, so a symlink planted in the destination can't redirect a write.
public final class RecoveryWriter: @unchecked Sendable {
    public static let deepScanFolder = "Deep Scan"
    static let readSize = 1 << 20

    private let device: BlockDevice
    private let destination: URL

    public init(device: BlockDevice, destination: URL) {
        self.device = device
        self.destination = destination
    }

    /// Recovers every item from `source`. Blocking; call from a background task. Checks for task
    /// cancellation between (and during) files.
    public func recover(
        _ source: inout some RecoveryItemSource,
        itemsTotal: Int,
        bytesTotal: UInt64,
        progress: @Sendable (RecoveryProgress) -> Void = { _ in }
    ) -> RecoveryOutcome {
        var outcome = RecoveryOutcome()
        var p = RecoveryProgress(itemsDone: 0, itemsTotal: itemsTotal, bytesDone: 0, bytesTotal: bytesTotal)
        var lastReport = ContinuousClock.now
        func report(force: Bool = false) {
            let now = ContinuousClock.now
            if force || now - lastReport >= .milliseconds(100) {
                lastReport = now
                progress(p)
            }
        }

        var stopped = false
        while !stopped {
            let batch: [RecoverableItem]
            do {
                guard let next = try source.nextBatch() else { break }
                batch = next
            } catch {
                outcome.failed.append(FailedFile(name: "Remaining files", reason: "Couldn't read the scan results: \(error.localizedDescription)"))
                break
            }
            for item in batch {
                if stopped { outcome.skipped += 1; continue }
                if Task.isCancelled {
                    outcome.wasCancelled = true
                    stopped = true
                    outcome.skipped += 1
                    continue
                }
                p.currentName = item.name
                report()
                let before = p.bytesDone
                switch recoverOne(item, progress: { p.bytesDone = before + $0; report() }) {
                case .success(let file):
                    outcome.recovered.append(file)
                case .failure(let failure):
                    outcome.failed.append(FailedFile(name: item.name, reason: failure.message))
                    switch failure {
                    case .cancelled: outcome.wasCancelled = true; stopped = true
                    case .sourceGone: outcome.sourceDisconnected = true; stopped = true
                    case .destinationFull: outcome.destinationFull = true; stopped = true
                    default: break
                    }
                }
                p.bytesDone = before + item.size
                p.itemsDone += 1
            }
        }
        p.currentName = nil
        report(force: true)
        return outcome
    }

    // MARK: One file

    enum Failure: Error {
        case cancelled, sourceGone, destinationFull
        case readError(String), writeError(String), empty

        var message: String {
            switch self {
            case .cancelled: "Recovery was stopped."
            case .sourceGone: "The source drive was disconnected."
            case .destinationFull: "The destination ran out of space."
            case .readError(let m): "Couldn't read it from the drive: \(m)"
            case .writeError(let m): "Couldn't save it: \(m)"
            case .empty: "It has no data to recover."
            }
        }
    }

    private func recoverOne(_ item: RecoverableItem, progress: (UInt64) -> Void) -> Result<RecoveredFile, Failure> {
        guard item.size > 0, !item.extents.isEmpty else { return .failure(.empty) }

        let folder: URL
        let fd: Int32
        let url: URL
        do {
            folder = try makeFolder(for: item)
            (fd, url) = try createUniqueFile(in: folder, name: Self.sanitize(item.name) ?? "Recovered file")
        } catch let error as Failure {
            return .failure(error)
        } catch {
            return .failure(.writeError(error.localizedDescription))
        }

        var written: UInt64 = 0
        var unreadable: UInt64 = 0
        func fail(_ f: Failure) -> Result<RecoveredFile, Failure> {
            close(fd)
            try? FileManager.default.removeItem(at: url)  // don't leave half-written files behind
            return .failure(f)
        }

        for extent in item.extents where written < item.size {
            var offset = extent.offset
            var remaining = min(extent.length, item.size - written)
            while remaining > 0 {
                if Task.isCancelled { return fail(.cancelled) }
                let count = Int(min(UInt64(Self.readSize), remaining))
                let data: Data
                do {
                    data = try readTolerantly(at: offset, count: count, unreadable: &unreadable)
                } catch BlockDeviceError.deviceGone {
                    return fail(.sourceGone)
                } catch {
                    return fail(.readError(String(describing: error)))
                }
                guard !data.isEmpty else { return fail(.readError("The data ends before the file does.")) }
                if let err = writeAll(fd, data) {
                    return fail(err == ENOSPC || err == EDQUOT ? .destinationFull : .writeError(String(cString: strerror(err))))
                }
                written += UInt64(data.count)
                offset += UInt64(data.count)
                remaining -= UInt64(data.count)
                progress(written)
            }
        }
        if fsync(fd) != 0, errno == ENOSPC { return fail(.destinationFull) }
        close(fd)

        var attributes: [FileAttributeKey: Any] = [:]
        if let m = item.modified { attributes[.modificationDate] = m }
        if let c = item.created ?? item.modified { attributes[.creationDate] = c }
        if !attributes.isEmpty { try? FileManager.default.setAttributes(attributes, ofItemAtPath: url.path) }

        return .success(RecoveredFile(name: item.name, url: url, size: written, unreadableBytes: unreadable))
    }

    /// Reads, re-reading sector by sector on an I/O error and filling unreadable sectors with zeros.
    private func readTolerantly(at offset: UInt64, count: Int, unreadable: inout UInt64) throws -> Data {
        do {
            return try device.read(at: offset, count: count)
        } catch BlockDeviceError.ioError {
            let bs = UInt64(device.blockSize)
            let end = min(offset + UInt64(count), device.size)
            var out = Data()
            var o = offset
            while o < end {
                let next = min((o / bs + 1) * bs, end)
                do {
                    out.append(try device.read(at: o, count: Int(next - o)))
                } catch BlockDeviceError.ioError {
                    out.append(Data(count: Int(next - o)))
                    unreadable += next - o
                }
                o = next
            }
            return out
        }
    }

    private func writeAll(_ fd: Int32, _ data: Data) -> Int32? {
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Int32? in
            var done = 0
            while done < raw.count {
                let n = write(fd, raw.baseAddress! + done, raw.count - done)
                if n < 0 {
                    if errno == EINTR { continue }
                    return errno
                }
                done += n
            }
            return nil
        }
    }

    // MARK: Paths

    private func makeFolder(for item: RecoverableItem) throws -> URL {
        var components: [String]
        switch item.origin {
        case .carved:
            components = [Self.deepScanFolder, Self.categoryFolder(item.category)]
        case .filesystem:
            components = (item.path ?? "").split(separator: "/").compactMap { Self.sanitize(String($0)) }
            if components.isEmpty && item.path == nil { components = ["Unknown Folder"] }
        }
        var folder = destination
        for c in components { folder.appendPathComponent(c, isDirectory: true) }
        // Sanitised components can't climb out, but check anyway.
        guard folder.standardizedFileURL.path.hasPrefix(destination.standardizedFileURL.path) else {
            throw Failure.writeError("Invalid folder name.")
        }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch let error as CocoaError where error.code == .fileWriteOutOfSpace {
            throw Failure.destinationFull
        }
        return folder
    }

    /// Creates `name`, or "name (2)", "name (3)", … if taken. Exclusive and doesn't follow symlinks.
    private func createUniqueFile(in folder: URL, name: String) throws -> (Int32, URL) {
        let ext = (name as NSString).pathExtension
        let stem = (name as NSString).deletingPathExtension
        for n in 1...10_000 {
            let candidate = n == 1 ? name : (ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(ext)")
            let url = folder.appendingPathComponent(candidate, isDirectory: false)
            let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
            if fd >= 0 { return (fd, url) }
            switch errno {
            case EEXIST: continue
            case ENOSPC, EDQUOT: throw Failure.destinationFull
            case let e: throw Failure.writeError(String(cString: strerror(e)))
            }
        }
        throw Failure.writeError("Too many files with the same name.")
    }

    /// Makes one untrusted path component safe, or returns `nil` if nothing usable remains.
    static func sanitize(_ raw: String) -> String? {
        var s = String(String.UnicodeScalarView(raw.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F }))
        s = s.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasPrefix(".") { s.removeFirst() }  // no "..", and no hidden files
        guard !s.isEmpty else { return nil }
        // APFS/HFS+ allow 255 UTF-8 bytes per name; keep the extension when shortening.
        if s.utf8.count > 255 {
            let ext = (s as NSString).pathExtension
            var stem = (s as NSString).deletingPathExtension
            let budget = 255 - (ext.isEmpty ? 0 : ext.utf8.count + 1)
            while stem.utf8.count > budget { stem.removeLast() }
            s = ext.isEmpty ? stem : "\(stem).\(ext)"
        }
        return s
    }

    static func categoryFolder(_ c: FileCategory) -> String {
        switch c {
        case .photo: "Photos"
        case .raw: "RAW Photos"
        case .video: "Videos"
        case .document: "Documents"
        case .archive: "Archives"
        case .other: "Other"
        }
    }
}
