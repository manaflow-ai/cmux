public import Foundation
import CmuxNextCompat
import os

/// Where the enrolled App Attest key id (it names a Secure Enclave key; it is not a secret) and the person's agreement
/// live. Called only from ``AnonInferenceLease``, off the main thread.
public nonisolated protocol AnonInferenceStore: Sendable {
    func loadKey() -> String?
    func saveKey(_ keyID: String)
    func clearKey()
    func loadAgreement() -> Bool
    func saveAgreement(at date: Date)
}

/// Small files in the app's Cloud folder: the key id per Cloud API host (a key enrolled with one backend is never sent
/// to another) and one agreement file; a relaunch reuses both.
public nonisolated struct AnonInferenceFiles: AnonInferenceStore {
    public let keyURL: URL
    public let agreementURL: URL
    private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "app.cloud.anon")

    public init(directory: URL, host: String) {
        let safe = host.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) || $0 == "." || $0 == "-" ? String($0) : "_" }.joined()
        keyURL = directory.appendingPathComponent("anon-key-\(safe.isEmpty ? "unknown" : safe)", isDirectory: false)
        agreementURL = directory.appendingPathComponent("agreed-v1", isDirectory: false)
    }

    public func loadKey() -> String? {
        guard let data = try? Data(blockingContentsOf: keyURL),
              let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty, text.count <= 512 else { return nil }
        return text
    }

    public func saveKey(_ keyID: String) { write(Data(keyID.utf8), to: keyURL) }

    public func clearKey() { try? FileManager.checked.removeItem(at: keyURL) }

    public func loadAgreement() -> Bool { FileManager.checked.fileExists(atPath: agreementURL.path) }

    public func saveAgreement(at date: Date) { write(Data(date.formatted(.iso8601).utf8), to: agreementURL) }

    private func write(_ data: Data, to url: URL) {
        do {
            try FileManager.checked.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try data.blockingWrite(to: url, options: [.atomic])
        } catch {
            logger.error("anon inference file not saved: \(String(describing: error), privacy: .public)")
        }
    }
}
