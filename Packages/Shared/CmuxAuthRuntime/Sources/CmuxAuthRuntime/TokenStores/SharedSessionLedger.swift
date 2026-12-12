#if canImport(CryptoKit)
import CryptoKit
#endif
public import Foundation

/// The sessions an app adopted from somewhere else (another app, a launch credentials file), kept on disk so
/// a later launch still knows they are not its own: a sign-out of one of them must leave the server session
/// alive, because the app it was copied from still uses it. Only SHA-256 digests are written, never a token.
///
/// The digest needs CryptoKit: where there is none (the Linux test build; no app runs there) nothing is recorded
/// and an adopted session is known as a copy for its process only, as before the ledger.
///
/// ```swift
/// let ledger = SharedSessionLedger(directory: credentialsDirectory)
/// ledger.record(refreshToken: adopted)
/// ledger.contains(refreshToken: adopted) // true, in this launch and the next
/// ```
public struct SharedSessionLedger: Sendable {
    private let fileURL: URL

    /// - Parameter directory: The app's credentials folder; the ledger is `adopted-sessions` inside it (0600).
    public init(directory: URL) {
        fileURL = directory.appendingPathComponent("adopted-sessions", isDirectory: false)
    }

    /// Records `refreshToken` as adopted. Idempotent.
    public func record(refreshToken: String) {
        guard !refreshToken.isEmpty, let digest = Self.digest(refreshToken),
              !contains(refreshToken: refreshToken) else { return }
        let directory = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        let descriptor = open(fileURL.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return }
        defer { close(descriptor) }
        let line = Array((digest + "\n").utf8)
        _ = line.withUnsafeBufferPointer { write(descriptor, $0.baseAddress, $0.count) }
    }

    /// Whether `refreshToken` was recorded by any launch of this app.
    public func contains(refreshToken: String) -> Bool {
        guard !refreshToken.isEmpty, let digest = Self.digest(refreshToken),
              let text = try? String(contentsOf: fileURL, encoding: .utf8) else { return false }
        return text.split(separator: "\n").contains { $0 == digest }
    }

    static func digest(_ token: String) -> String? {
        #if canImport(CryptoKit)
        return SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
        #else
        return nil
        #endif
    }
}
