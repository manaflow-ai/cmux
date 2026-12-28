public import Foundation

/// The bundled cmux's stand-in for a `cmux cloud api` child: records every request it is given and prints `script`'s
/// answer line, or throws as the child's runner does. A test passes `run` as a `CloudDaemon`'s `daemonCall`.
public nonisolated final class CloudAPIFakeDaemon: @unchecked Sendable {
    /// What the fake child prints for the `index`th request of `call` (0-based), or throws as the child runner does.
    public typealias Script = @Sendable (_ call: String, _ args: [String: Any], _ index: Int) throws -> String

    // @unchecked: `seen` is read and written only under `lock`.
    private let lock = NSLock()
    private var seen: [(call: String, request: [String: Any])] = []
    private let script: Script

    public init(_ script: @escaping Script) { self.script = script }

    public var requests: [[String: Any]] { lock.withLock { seen.map(\.request) } }

    /// The args of every request of `call`, in order.
    public func args(_ call: String) -> [[String: Any]] {
        lock.withLock { seen.filter { $0.call == call }.map { $0.request["args"] as? [String: Any] ?? [:] } }
    }

    public func run(_ input: Data) throws -> Data {
        let request = (try JSONSerialization.jsonObject(with: input) as? [String: Any]) ?? [:]
        let call = request["call"] as? String ?? ""
        let index = lock.withLock { () -> Int in
            seen.append((call, request))
            return seen.filter { $0.call == call }.count - 1
        }
        return Data((try script(call, request["args"] as? [String: Any] ?? [:], index) + "\n").utf8)
    }
}
