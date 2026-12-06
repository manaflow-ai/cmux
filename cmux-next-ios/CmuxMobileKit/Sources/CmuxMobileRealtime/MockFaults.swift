#if DEBUG
import Foundation

/// `CMUX_MOBILE_FAULTS=key=mode,...` (env): faults for the in-action states report
/// (cmuxterm-hq `reports/ios-states`, `InActionChiefCaptureUITests`). Unset, nothing changes.
/// - `openai.key=none`: the key lives in memory for this run only, none at launch (never the Keychain);
/// - `openai.keyCheck=hang|STATUS`: OpenAI never answers the key check, or answers with that HTTP status.
enum MockFaults {
    static func mode(_ key: String) -> String? {
        let raw = ProcessInfo.processInfo.environment["CMUX_MOBILE_FAULTS"] ?? ""
        for pair in raw.split(separator: ",") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            if kv.first.map(String.init) == key { return kv.count > 1 ? String(kv[1]) : "on" }
        }
        return nil
    }
}

/// The `openai.key=none` store: this run's key, in memory.
final class MemoryOpenAIKeyStore: OpenAIKeyStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var key: String?

    func load() -> String? { lock.withLock { key } }
    func save(_ key: String) throws { lock.withLock { self.key = key } }
    func delete() throws { lock.withLock { key = nil } }
}
#endif

#if DEBUG
/// OpenAI as `openai.keyCheck` says it answers: never (`hang`), or with that HTTP status.
struct MockKeyCheckHTTP: VoiceCallHTTP {
    func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let fault = MockFaults.mode("openai.keyCheck") ?? "200"
        guard let status = Int(fault) else {
            while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
            throw CancellationError()
        }
        try await Task.sleep(for: .milliseconds(600))
        let url = request.url ?? URL(string: "https://api.openai.com")!
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        return (Data(#"{"error":{"message":"mock"}}"#.utf8), response)
    }
}
#endif
