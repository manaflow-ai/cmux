public import Foundation

/// Checked JSON-line connection to this Mac's acpmux daemon (`AcpmuxCheckedLine`).
public nonisolated protocol AcpmuxLineConnecting: AnyObject, Sendable {
    func start(send first: Data, onLine: @escaping @Sendable (Data) -> Void, onClose: @escaping @Sendable () -> Void)
    func send(_ data: Data)
    func cancel()
    func personProof(nonce: String, connection: String) -> String?
}

/// Acpmux socket path and checked-line factory (`AcpmuxEnvironment`).
public nonisolated protocol AcpmuxLineEnvironment: Sendable {
    var socketPath: String { get }
    func makeCheckedLine() -> any AcpmuxLineConnecting
}

/// Local acpmux WebSocket endpoint provider (`AgentPaneHostProviding`).
public nonisolated protocol AcpmuxLocalConnectionProviding: Sendable {
    func localAcpmuxConnection() async -> (url: URL, token: String)?
}
