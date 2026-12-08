import Foundation

/// The bundled cmux's stand-in for `CloudDaemon` tests: records every `cloud.*` request it is given (one JSON request
/// on the child's stdin) and prints `script`'s answer line. It was `CloudDaemonRunTests.FakeDaemon` until #76577
/// removed that suite with Cloud v1 runs; the Slack and VM agent key suites still use it.
nonisolated final class FakeCloudDaemon: @unchecked Sendable {
    /// What the fake child prints for the `index`th request of `call` (0-based), or throws as the child runner does.
    typealias Script = @Sendable (_ call: String, _ args: [String: Any], _ index: Int) throws -> String

    // @unchecked: `seen` is read and written only under `lock`.
    private let lock = NSLock()
    private var seen: [(call: String, request: [String: Any])] = []
    private let script: Script

    init(_ script: @escaping Script) { self.script = script }

    var requests: [[String: Any]] { lock.withLock { seen.map(\.request) } }

    /// The args of every request of `call`, in order.
    func args(_ call: String) -> [[String: Any]] {
        lock.withLock { seen.filter { $0.call == call }.map { $0.request["args"] as? [String: Any] ?? [:] } }
    }

    func run(_ input: Data) throws -> Data {
        let request = (try JSONSerialization.jsonObject(with: input) as? [String: Any]) ?? [:]
        let call = request["call"] as? String ?? ""
        let index = lock.withLock { () -> Int in
            seen.append((call, request))
            return seen.filter { $0.call == call }.count - 1
        }
        return Data((try script(call, request["args"] as? [String: Any] ?? [:], index) + "\n").utf8)
    }
}
