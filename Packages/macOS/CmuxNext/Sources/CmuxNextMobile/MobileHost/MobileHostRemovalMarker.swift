public import Foundation

/// Remembers that the owner removed this Mac from the account's devices, so the app
/// does not register it again after a relaunch. It lives in hostd's state folder
/// (`<directory>/removed`, mode 0600) and holds the account key it applies to
/// (user and team) on its first line and, on a second, the device id it forgot: another
/// account, or the person allowing iPhone connections again, clears it.
public struct MobileHostRemovalMarker: Sendable {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public var file: URL { directory.appendingPathComponent("removed", isDirectory: false) }

    /// The account key the removal applies to, nil when this Mac is not removed.
    public func account() -> String? {
        line(0)
    }

    /// The device id the removal forgot, nil when none was recorded (a marker an older build
    /// wrote). Allow Again deletes it on the service: a Mac stopped by a hub's quiet-socket close
    /// (not a real removal) still has that row, and phones would list it offline beside the new one.
    public func forgottenDeviceID() -> String? {
        line(1)
    }

    private func line(_ index: Int) -> String? {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard index < lines.count else { return nil }
        let value = String(lines[index]).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    /// Records the removal for `account` and forgets this Mac's device id, so allowing
    /// connections again registers a new device.
    public func record(account: String, identity: MobileHostDeviceIdentity) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let text = [account, identity.storedID()].compactMap { $0 }.joined(separator: "\n")
        try Data(text.utf8).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        identity.forget()
    }

    /// The person allowed connections again (or another account signed in).
    public func clear() {
        try? FileManager.default.removeItem(at: file)
    }
}
