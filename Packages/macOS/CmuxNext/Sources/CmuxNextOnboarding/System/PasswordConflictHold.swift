public import CmuxNextCompat
public import CmuxNextBrowserCore; public import CmuxNextWakeups
public import CmuxNextBrowserImport

/// The sign-ins an import found saved with another password (cx-dwg.6): a
/// CSV, or every source profile of an Import from Browser run (cx-dwg.8),
/// each kept with the profile it was written to.
@MainActor
public final class PasswordConflictHold {
    public typealias Replace = @MainActor (ChromiumPasswordRows, BrowserProfileID) async throws -> ChromiumPasswordReplaceResult

    private let write: Replace
    private var batches: [(profile: BrowserProfileID, logins: [ImportedLogin])] = []

    public init(replace write: @escaping Replace) {
        self.write = write
    }

    public var count: Int { batches.reduce(0) { $0 + $1.logins.count } }

    /// One store write's conflicts, beside any earlier write's.
    public func keep(_ logins: [ImportedLogin], profile: BrowserProfileID) {
        guard !logins.isEmpty else { return }
        batches.append((profile, logins))
    }

    /// Saves the held passwords over the saved ones, one write per profile.
    public func replace() async throws -> ChromiumPasswordReplaceResult {
        let held = batches
        batches = []
        defer { withExtendedLifetime(held) {} }
        var total = ChromiumPasswordReplaceResult(updated: 0, missing: 0, rejected: 0)
        var failure: (any Error)?
        for batch in held {
            let rows = Self.rows(batch.logins) { for login in batch.logins { login.password.zero() } }
            do {
                let result = try await write(rows, batch.profile)
                guard !result.storeFailed else { throw PasswordImporter.Failure.storeUnavailable }
                total.updated += result.updated
                total.missing += result.missing
                total.rejected += result.rejected
            } catch {
                for login in batch.logins { login.password.zero() }
                failure = failure ?? error
                total.rejected += batch.logins.count
            }
        }
        if let failure, total.updated == 0 { throw failure }
        return total
    }

    /// The toast went without Replace: the saved passwords stay.
    public func release() {
        for batch in batches { for login in batch.logins { login.password.zero() } }
        batches = []
    }

    /// Rows pointing into the logins' passwords, which must outlive the write.
    public nonisolated static func rows(_ logins: [ImportedLogin], afterCopy: (@Sendable () -> Void)?) -> ChromiumPasswordRows {
        ChromiumPasswordRows(logins.map { login in
            (url: login.url, signonRealm: login.signonRealm, username: login.username,
             password: login.password.unsafeBytesWhileAlive, created: login.created)
        }, afterCopy: afterCopy)
    }
}
