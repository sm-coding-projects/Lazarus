import DiskAccess
import Foundation
import Testing
@testable import LazarusCore

/// Stand-in helper that serves a temp image file instead of `/dev/rdiskN`, exercising the real
/// `LazarusHelperProtocol` interface over a real (anonymous, in-process) XPC connection.
private final class FakeHelper: NSObject, LazarusHelperProtocol, NSXPCListenerDelegate {
    let imagePath: String
    init(imagePath: String) { self.imagePath = imagePath }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection c: NSXPCConnection) -> Bool {
        c.exportedInterface = NSXPCInterface(with: LazarusHelperProtocol.self)
        c.exportedObject = self
        c.resume()
        return true
    }

    func version(reply: @escaping @Sendable (String) -> Void) { reply("42") }
    func shutdown(reply: @escaping @Sendable () -> Void) { reply() }

    func openDevice(bsdName: String, reply: @escaping @Sendable (FileHandle?, NSError?) -> Void) {
        guard DeviceAccessPolicy.isValidBSDName(bsdName) else {
            return reply(nil, HelperError.make(.invalidDevice, "bad name"))
        }
        let fd = open(imagePath, O_RDONLY)
        reply(FileHandle(fileDescriptor: fd, closeOnDealloc: true), nil)
    }
}

@Suite("XPC contract", .serialized)
struct XPCContractTests {
    private func withHelper<T>(_ body: (LazarusHelperProtocol) async throws -> T) async throws -> T {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("lazarus-xpc-\(UUID()).img")
        try Data((0..<4096).map { UInt8($0 & 0xFF) }).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let helper = FakeHelper(imagePath: url.path)
        let listener = NSXPCListener.anonymous()
        listener.delegate = helper
        listener.resume()
        defer { listener.invalidate() }

        let connection = NSXPCConnection(listenerEndpoint: listener.endpoint)
        connection.remoteObjectInterface = NSXPCInterface(with: LazarusHelperProtocol.self)
        connection.resume()
        defer { connection.invalidate() }

        let proxy = try #require(connection.remoteObjectProxy as? LazarusHelperProtocol)
        return try await body(proxy)
    }

    @Test func versionRoundTrips() async throws {
        let v: String = try await withHelper { proxy in
            await withCheckedContinuation { c in proxy.version { c.resume(returning: $0) } }
        }
        #expect(v == "42")
    }

    @Test func fileHandleCrossesXPCAndIsReadableAsBlockDevice() async throws {
        let bytes: Data = try await withHelper { proxy in
            let handle: FileHandle = try await withCheckedThrowingContinuation { c in
                proxy.openDevice(bsdName: "disk9") { h, e in
                    if let h { c.resume(returning: h) } else { c.resume(throwing: e ?? CancellationError()) }
                }
            }
            let device = try FileBlockDevice(fileHandle: handle)
            #expect(device.size == 4096)
            return try device.read(at: 254, count: 4)
        }
        #expect(Array(bytes) == [254, 255, 0, 1])
    }

    @Test func helperErrorsCrossXPCWithDomainAndCode() async throws {
        let error: NSError? = try await withHelper { proxy in
            await withCheckedContinuation { c in proxy.openDevice(bsdName: "../etc") { _, e in c.resume(returning: e) } }
        }
        #expect(error?.domain == HelperError.domain)
        #expect(error?.code == HelperError.Code.invalidDevice.rawValue)
    }
}
