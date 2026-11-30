import Foundation

/// Read-only random access to a disk or a disk image.
///
/// Scanners only use this interface, so a live device (descriptor from the helper) and an image
/// file (image-first mode, tests) behave the same.
public protocol BlockDevice: Sendable {
    /// Total size in bytes.
    var size: UInt64 { get }
    /// Sector size. Raw devices require reads aligned to it; `read` takes care of that.
    var blockSize: Int { get }
    /// Reads up to `count` bytes starting at `offset`. Returns fewer bytes only at the end of the
    /// device. Any alignment works.
    func read(at offset: UInt64, count: Int) throws -> Data
}

public enum BlockDeviceError: Error, Equatable, Sendable {
    /// The device was removed (`ENXIO`/`ENODEV`/`EBADF` after removal).
    case deviceGone
    /// A read failed at `offset`, usually a bad sector. A yanked USB drive can also report `EIO`
    /// first, so scanners double-check with `DriveWatcher` before treating it as damage.
    case ioError(offset: UInt64, errno: Int32)
    case offsetOutOfRange
    case openFailed(errno: Int32)
    case notADevice

    init(errno err: Int32, offset: UInt64) {
        switch err {
        case ENXIO, ENODEV, EBADF: self = .deviceGone
        default: self = .ioError(offset: offset, errno: err)
        }
    }
}

/// `BlockDevice` backed by a file descriptor: a raw character device (`/dev/rdiskN`) or a
/// regular file. Uses `pread`, so concurrent reads are safe and the file offset is never shared.
public final class FileBlockDevice: BlockDevice, @unchecked Sendable {
    // Immutable after init; `pread` on one fd from several threads is safe.
    private let handle: FileHandle
    public let size: UInt64
    public let blockSize: Int

    /// Wraps an already-open, read-only descriptor (e.g. one handed over by the helper).
    public init(fileHandle: FileHandle) throws {
        handle = fileHandle
        let fd = fileHandle.fileDescriptor

        var st = stat()
        guard fstat(fd, &st) == 0 else { throw BlockDeviceError.openFailed(errno: errno) }

        switch st.st_mode & S_IFMT {
        case S_IFCHR, S_IFBLK:
            var sectorSize: UInt32 = 0
            var sectorCount: UInt64 = 0
            guard ioctl(fd, DiskIOCTL.getBlockSize, &sectorSize) == 0,
                  ioctl(fd, DiskIOCTL.getBlockCount, &sectorCount) == 0,
                  sectorSize > 0
            else { throw BlockDeviceError.openFailed(errno: errno) }
            blockSize = Int(sectorSize)
            size = sectorCount * UInt64(sectorSize)
        case S_IFREG:
            blockSize = 512
            size = UInt64(st.st_size)
        default:
            throw BlockDeviceError.notADevice
        }
    }

    /// Opens a disk image (or any regular file) read-only.
    public convenience init(imageAt url: URL) throws {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { throw BlockDeviceError.openFailed(errno: errno) }
        try self.init(fileHandle: FileHandle(fileDescriptor: fd, closeOnDealloc: true))
    }

    public func read(at offset: UInt64, count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        guard offset < size else {
            if offset == size { return Data() }
            throw BlockDeviceError.offsetOutOfRange
        }
        let wanted = Int(min(UInt64(count), size - offset))

        // Raw devices reject unaligned I/O (EINVAL), so read the aligned span that covers the request
        // and slice it.
        let bs = UInt64(blockSize)
        let alignedStart = offset / bs * bs
        let end = offset + UInt64(wanted)
        let alignedEnd = min((end + bs - 1) / bs * bs, size)
        let span = Int(alignedEnd - alignedStart)

        var buffer = Data(count: span)
        let got = try buffer.withUnsafeMutableBytes { raw in
            try preadFully(into: raw, at: alignedStart)
        }
        let head = Int(offset - alignedStart)
        guard got > head else { return Data() }
        return buffer.subdata(in: head..<min(head + wanted, got))
    }

    private func preadFully(into raw: UnsafeMutableRawBufferPointer, at start: UInt64) throws -> Int {
        let fd = handle.fileDescriptor
        var done = 0
        while done < raw.count {
            let n = pread(fd, raw.baseAddress! + done, raw.count - done, off_t(start) + off_t(done))
            if n > 0 {
                done += n
            } else if n == 0 {
                break  // end of file
            } else if errno == EINTR {
                continue
            } else {
                throw BlockDeviceError(errno: errno, offset: start + UInt64(done))
            }
        }
        return done
    }
}

/// `<sys/disk.h>` ioctls. The C macros (`_IOR`) aren't imported into Swift, so they're spelled out:
/// `IOC_OUT | (sizeof(T) << 16) | ('d' << 8) | n`.
enum DiskIOCTL {
    static let getBlockSize: UInt = 0x4004_6418   // DKIOCGETBLOCKSIZE  _IOR('d', 24, uint32_t)
    static let getBlockCount: UInt = 0x4008_6419  // DKIOCGETBLOCKCOUNT _IOR('d', 25, uint64_t)
}
