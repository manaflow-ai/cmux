public import CmuxEgress
public import Foundation
import LocalAuthentication
import Security

/// The real file system.
public struct LiveFileReader: FileReading {
    public init() {}
    public func data(at url: URL) -> Data? { try? Data(contentsOf: url) }
    public func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
}

/// Keychain presence by attributes only: `kSecReturnAttributes` without
/// `kSecReturnData` never decrypts the item, so macOS shows no prompt and
/// cmux never holds the other app's secret.
public struct SystemKeychainProbe: KeychainProbing {
    public init() {}

    public func hasGenericPassword(service: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnAttributes as String: true,
            kSecUseAuthenticationContext as String: NoPromptContext.make(),
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        // Interaction-not-allowed still proves the item exists.
        return status == errSecSuccess || status == errSecInteractionNotAllowed
    }

    public func genericPassword(service: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnData as String: true,
        ]
        var result: CFTypeRef?
        // Only `CredentialResolver` reads this, on the person's Connect: the prompt for Codex's own item is
        // their consent.
        // keychain-prompt: consent
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }
}

/// A local model server answers an HTTP GET within the deadline. Loopback
/// only; no credentials are sent.
public struct HTTPServerProbe: LocalServerProbing {
    let session: URLSession
    let timeout: Duration

    public init(session: URLSession = CmuxEgress.shared(site: "CmuxNextCodeRouter.LiveProbes"), timeout: Duration = .milliseconds(800)) {
        self.session = session
        self.timeout = timeout
    }

    @concurrent public func isReachable(_ url: URL) async -> Bool {
        var request = URLRequest(url: url, timeoutInterval: TimeInterval(timeout.components.seconds) + 1)
        request.httpMethod = "GET"
        let session = session, prepared = request
        do {
            let (_, response) = try await Self.withDeadline(timeout) {
                try await session.data(for: prepared)
            }
            return (response as? HTTPURLResponse).map { (200..<500).contains($0.statusCode) } ?? false
        } catch {
            return false
        }
    }

    struct DeadlineExceeded: Error {}

    /// Runs `operation`, cancelling it and throwing `DeadlineExceeded` when it outlives `duration`.
    static func withDeadline<T: Sendable>(_ duration: Duration, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        // concurrency-allow: callers pass cancellation-aware work (URLSession)
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                // wakeup-allow: one-shot deadline (HTTP control-plane / loopback probe)
                try await ContinuousClock().sleep(for: duration)
                throw DeadlineExceeded()
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw DeadlineExceeded() }
            return first
        }
    }
}
