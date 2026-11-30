import DiskAccess
import Foundation
import LazarusCore

enum HelperClientError: LocalizedError {
    case connectionFailed(Error)
    case noProxy
    case refused(String)

    var errorDescription: String? {
        switch self {
        case .connectionFailed(let error):
            "Lazarus couldn't reach its disk access helper (\(error.localizedDescription)). Check that it's allowed in System Settings › General › Login Items & Extensions."
        case .noProxy:
            "Lazarus couldn't talk to its disk access helper."
        case .refused(let message):
            message
        }
    }
}

/// Talks to `LazarusHelper` over XPC. A single connection is kept open and recreated after
/// it's invalidated (helper crashed, idle exit, reinstalled).
final class HelperClient: @unchecked Sendable {
    static let shared = HelperClient()

    let serviceName: String
    private let lock = NSLock()
    private var connection: NSXPCConnection?

    init(appIdentifier: String = Bundle.main.bundleIdentifier ?? "lazarus") {
        serviceName = HelperIdentity.helperIdentifier(forAppIdentifier: appIdentifier)
    }

    func version() async throws -> String {
        try await call { proxy, finish in
            proxy.version { finish(.success($0)) }
        }
    }

    func shutdown() async throws {
        try await call { proxy, finish in
            proxy.shutdown { finish(.success(())) }
        }
    }

    /// Asks the helper for a read-only descriptor and wraps it as a `BlockDevice`.
    func openDevice(bsdName: String) async throws -> FileBlockDevice {
        let handle: FileHandle = try await call { proxy, finish in
            proxy.openDevice(bsdName: bsdName) { handle, error in
                if let handle {
                    finish(.success(handle))
                } else {
                    finish(.failure(HelperClientError.refused(error?.localizedDescription ?? "The helper refused to open \(bsdName).")))
                }
            }
        }
        return try FileBlockDevice(fileHandle: handle)
    }

    // MARK: - Plumbing

    private func call<T: Sendable>(
        _ body: @escaping (LazarusHelperProtocol, @escaping @Sendable (Result<T, Error>) -> Void) -> Void
    ) async throws -> T {
        let connection = currentConnection()
        return try await withCheckedThrowingContinuation { continuation in
            let once = OnceFlag()
            let finish: @Sendable (Result<T, Error>) -> Void = { result in
                if once.claim() { continuation.resume(with: result) }
            }
            let proxy = connection.remoteObjectProxyWithErrorHandler { error in
                finish(.failure(HelperClientError.connectionFailed(error)))
            }
            guard let helper = proxy as? LazarusHelperProtocol else {
                finish(.failure(HelperClientError.noProxy))
                return
            }
            body(helper, finish)
        }
    }

    private func currentConnection() -> NSXPCConnection {
        lock.lock()
        defer { lock.unlock() }
        if let connection { return connection }

        let connection = NSXPCConnection(machServiceName: serviceName, options: .privileged)
        connection.remoteObjectInterface = NSXPCInterface(with: LazarusHelperProtocol.self)
        // Only trust a helper signed the same way as this app.
        if let requirement = CodeSigning.peerRequirement(
            identifier: serviceName, teamID: CodeSigning.currentTeamID(), allowAdHoc: Self.allowAdHoc
        ) {
            connection.setCodeSigningRequirement(requirement)
        }
        connection.invalidationHandler = { [weak self] in self?.dropConnection() }
        connection.interruptionHandler = { [weak self] in self?.dropConnection() }
        connection.resume()
        self.connection = connection
        return connection
    }

    private func dropConnection() {
        lock.lock()
        defer { lock.unlock() }
        connection = nil
    }

    #if DEBUG
    private static let allowAdHoc = true
    #else
    private static let allowAdHoc = false
    #endif
}
