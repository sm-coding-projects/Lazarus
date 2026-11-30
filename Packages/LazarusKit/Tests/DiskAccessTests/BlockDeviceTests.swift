import Foundation
import Testing
@testable import DiskAccess

@Suite("FileBlockDevice")
struct BlockDeviceTests {
    /// A 10 000-byte image where byte `i` is `i % 251` (prime, so block boundaries never line up
    /// with the pattern).
    private static func makeImage(size: Int = 10_000) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("lazarus-\(UUID().uuidString).img")
        try Data((0..<size).map { UInt8($0 % 251) }).write(to: url)
        return url
    }

    private static func expected(_ range: Range<Int>) -> Data { Data(range.map { UInt8($0 % 251) }) }

    @Test func reportsSizeOfImage() throws {
        let url = try Self.makeImage()
        defer { try? FileManager.default.removeItem(at: url) }
        let device = try FileBlockDevice(imageAt: url)
        #expect(device.size == 10_000)
        #expect(device.blockSize == 512)
    }

    @Test(arguments: [(0, 512), (1, 1), (511, 2), (700, 3000), (9_990, 100), (0, 10_000)])
    func unalignedReadsReturnExactBytes(offset: Int, count: Int) throws {
        let url = try Self.makeImage()
        defer { try? FileManager.default.removeItem(at: url) }
        let device = try FileBlockDevice(imageAt: url)
        let data = try device.read(at: UInt64(offset), count: count)
        #expect(data == Self.expected(offset..<min(offset + count, 10_000)))
    }

    @Test func readAtEndIsEmptyAndPastEndThrows() throws {
        let url = try Self.makeImage()
        defer { try? FileManager.default.removeItem(at: url) }
        let device = try FileBlockDevice(imageAt: url)
        #expect(try device.read(at: 10_000, count: 10).isEmpty)
        #expect(throws: BlockDeviceError.offsetOutOfRange) { try device.read(at: 10_001, count: 1) }
    }

    @Test func missingImageFailsToOpen() {
        #expect(throws: BlockDeviceError.openFailed(errno: ENOENT)) {
            try FileBlockDevice(imageAt: URL(fileURLWithPath: "/nonexistent/lazarus.img"))
        }
    }

    @Test func errnoMapping() {
        #expect(BlockDeviceError(errno: ENXIO, offset: 0) == .deviceGone)
        #expect(BlockDeviceError(errno: ENODEV, offset: 0) == .deviceGone)
        #expect(BlockDeviceError(errno: EIO, offset: 4096) == .ioError(offset: 4096, errno: EIO))
    }

    @Test func ioctlConstantsMatchSysDiskH() {
        // _IOR(g, n, t) = 0x40000000 | (sizeof(t) & 0x1fff) << 16 | g << 8 | n
        func ior(_ n: UInt, size: UInt) -> UInt { 0x4000_0000 | (size << 16) | (UInt(UInt8(ascii: "d")) << 8) | n }
        #expect(DiskIOCTL.getBlockSize == ior(24, size: 4))
        #expect(DiskIOCTL.getBlockCount == ior(25, size: 8))
    }
}

@Suite("Device access policy")
struct DeviceAccessPolicyTests {
    @Test(arguments: ["disk0", "disk4s2", "disk12s10", "disk5s1s1"])
    func acceptsDiskNodes(_ name: String) {
        #expect(DeviceAccessPolicy.isValidBSDName(name))
    }

    @Test(arguments: ["", "disk", "rdisk4", "disk4s", "disk4p2", "disk4s2/../../etc", "../disk4", "disk4 ", "disk٤", "disk4s1s"])
    func rejectsEverythingElse(_ name: String) {
        #expect(!DeviceAccessPolicy.isValidBSDName(name))
    }

    private let tree: [String: String] = [
        "disk0": "disk0", "disk0s2": "disk0", "disk3s1s1": "disk0", "disk3s5": "disk0",
        "disk6": "disk6", "disk6s2": "disk6",
    ]

    @Test func refusesAnyNodeOfTheBootDisk() {
        for name in ["disk0", "disk0s2", "disk3s5"] {
            #expect(DeviceAccessPolicy.evaluate(bsdName: name, bootVolumeBSDName: "disk3s1s1", physicalRoot: { tree[$0] }) == .bootDisk)
        }
    }

    @Test func allowsOtherDisksWithRawPath() {
        #expect(DeviceAccessPolicy.evaluate(bsdName: "disk6s2", bootVolumeBSDName: "disk3s1s1", physicalRoot: { tree[$0] })
                == .allowed(rawDevicePath: "/dev/rdisk6s2"))
    }

    @Test func rejectsUnknownAndMalformed() {
        #expect(DeviceAccessPolicy.evaluate(bsdName: "disk9", bootVolumeBSDName: nil, physicalRoot: { tree[$0] }) == .noSuchDevice)
        #expect(DeviceAccessPolicy.evaluate(bsdName: "/etc/passwd", bootVolumeBSDName: nil, physicalRoot: { tree[$0] }) == .invalidName)
    }

    @Test(.tags(.integration))
    func liveBootDiskIsRefused() throws {
        let boot = try #require(BootVolume.bsdName())
        #expect(DeviceAccessPolicy.evaluate(bsdName: boot) == .bootDisk)
        #expect(IORegistryInspector.physicalRoot(ofBSDName: "disk0") == "disk0")
        #expect(IORegistryInspector.physicalRoot(ofBSDName: "disk987") == nil)
    }
}
