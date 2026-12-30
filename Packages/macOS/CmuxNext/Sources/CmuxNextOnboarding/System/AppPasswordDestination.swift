public import CmuxNextCompat
public import CmuxNextBrowserCore; public import CmuxNextWakeups
public import CmuxNextBrowserImport
import Foundation

/// Imported passwords go to the target profile's Chromium password store
/// (`CEFEngine.importPasswords`, fork API 15), the store autofill reads,
/// encrypted with cmux's own "cmux Safe Storage" key.
public struct AppPasswordDestination: PasswordDestination {
    public let available: Bool
    public var hold: PasswordConflictHold?
    public let write: @MainActor @Sendable (ChromiumPasswordRows, BrowserProfileID) async throws -> ChromiumPasswordWriteResult

    public init(available: Bool, hold: PasswordConflictHold? = nil,
                write: @escaping @MainActor @Sendable (ChromiumPasswordRows, BrowserProfileID) async throws -> ChromiumPasswordWriteResult) {
        self.available = available
        self.hold = hold
        self.write = write
    }

    public var isAvailable: Bool { available }

    public func add(_ logins: [ImportedLogin], toProfile profileID: String) async throws -> PasswordStoreReply {
        guard let profile = BrowserProfileRecord.engineProfile(for: profileID) else { throw PasswordImporter.Failure.storeUnavailable }
        // The password pointers are valid while `logins` is alive; the defer keeps it alive past the write.
        defer { withExtendedLifetime(logins) {} }
        let zeroAll: @Sendable () -> Void = { for login in logins { login.password.zero() } }
        let rows = PasswordConflictHold.rows(logins, afterCopy: hold == nil ? zeroAll : nil)
        let result: ChromiumPasswordWriteResult
        do {
            result = try await write(rows, profile)
            guard !result.storeFailed else { throw PasswordImporter.Failure.storeUnavailable }
        } catch is CancellationError {
            zeroAll()
            throw CancellationError()
        } catch {
            zeroAll()
            throw PasswordImporter.Failure.storeUnavailable
        }
        if let hold {
            let conflicts = Set(result.conflictIndices.filter(logins.indices.contains))
            for (index, login) in logins.enumerated() where !conflicts.contains(index) { login.password.zero() }
            await hold.keep(conflicts.sorted().map { logins[$0] }, profile: profile)
        }
        return PasswordStoreReply(added: result.added, duplicate: result.duplicate, conflict: result.conflict, rejected: result.rejected)
    }
}
