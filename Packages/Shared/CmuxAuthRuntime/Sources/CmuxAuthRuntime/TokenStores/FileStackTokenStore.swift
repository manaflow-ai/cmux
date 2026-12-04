public import Foundation

/// File-backed token store: writes to a JSON document with 0600 mode inside an
/// injected directory.
///
/// On macOS this is chosen over both the login keychain (prompts on every
/// ad-hoc Debug rebuild) and the data-protection keychain (fails with
/// errSecMissingEntitlement without a keychain-access-groups entitlement Debug
/// builds don't have). Atomic writes so a kill-during-reload can't drop the
/// refresh token.
///
/// ```swift
/// let store = FileStackTokenStore(directory: appSupport
///     .appendingPathComponent("cmux", isDirectory: true)
///     .appendingPathComponent(bundleID, isDirectory: true))
/// ```
public actor FileStackTokenStore: StackAuthTokenStoreProtocol {
    private struct Snapshot: Codable {
        var accessToken: String?
        var refreshToken: String?
    }

    private let log = AuthDebugLog()
    private let fileURL: URL
    private var cache: Snapshot?
    /// The file as it was when `cache` was read or written: another process's write (an overlapping instance
    /// during an update, a CLI helper) changes it, and the next read goes back to the disk.
    private var cachedSignature: FileSignature?

    private struct FileSignature: Equatable {
        var inode: UInt64, size: UInt64, modified: TimeInterval
    }

    /// Creates a file store persisting to `credentials.json` inside `directory`.
    /// - Parameter directory: The directory to create (0700) and write into;
    ///   injected so the type never reaches for the user's filesystem layout
    ///   itself and tests can use a temp directory.
    public init(directory: URL) {
        self.fileURL = directory.appendingPathComponent("credentials.json", isDirectory: false)
    }

    public func reloadFromBacking() async {
        cache = nil
        cachedSignature = nil
    }

    public func getStoredAccessToken() async -> String? {
        loadIfNeeded().accessToken
    }

    public func getStoredRefreshToken() async -> String? {
        loadIfNeeded().refreshToken
    }

    public func setTokens(accessToken: String?, refreshToken: String?) async {
        log.log("file.setTokens: hasAccess=\(accessToken?.isEmpty == false) hasRefresh=\(refreshToken?.isEmpty == false)")
        var snapshot = loadIfNeeded()
        snapshot.accessToken = (accessToken?.isEmpty == false) ? accessToken : nil
        snapshot.refreshToken = (refreshToken?.isEmpty == false) ? refreshToken : nil
        write(snapshot)
    }

    public func clearTokens() async {
        log.log("clearTokens called")
        write(Snapshot(accessToken: nil, refreshToken: nil))
    }

    @discardableResult
    public func clearTokensIfCurrent(accessToken: String?, refreshToken: String?) async -> Bool {
        let stored = loadIfNeeded()
        let snapshot = AuthTokenSnapshot(
            accessToken: stored.accessToken,
            refreshToken: stored.refreshToken
        )
        guard snapshot.matches(expectedAccessToken: accessToken, expectedRefreshToken: refreshToken) else {
            log.log("file.clearTokensIfCurrent: skipped stale clear")
            return false
        }
        log.log("file.clearTokensIfCurrent: cleared matching tokens")
        write(Snapshot(accessToken: nil, refreshToken: nil))
        return true
    }

    /// Replaces tokens only while the stored refresh token is still `compareRefreshToken`.
    ///
    /// The compare value is the staleness guard. A double-nil replacement is the
    /// Stack SDK's `RefreshOutcome.definitivelyRejected` clear, and must delete
    /// the persisted session once the current refresh token still matches.
    public func compareAndSet(
        compareRefreshToken: String,
        newRefreshToken: String?,
        newAccessToken: String?
    ) async {
        // The disk, not the cache: another process may have stored a newer session since this one read it,
        // and a definitive rejection of the old refresh token must never clear that newer one.
        cache = nil
        let current = loadIfNeeded().refreshToken
        let matches = current == compareRefreshToken
        log.log("file.compareAndSet: matches=\(matches) hasNewRefresh=\(newRefreshToken?.isEmpty == false) hasNewAccess=\(newAccessToken?.isEmpty == false) \(AccessTokenLifetime.logFields(newAccessToken))")
        guard matches else { return }
        if newRefreshToken == nil && newAccessToken == nil {
            log.log("file.compareAndSet: refresh failed with a definitive rejection; cleared the stored session")
        }
        await setTokens(accessToken: newAccessToken, refreshToken: newRefreshToken)
    }

    private func loadIfNeeded() -> Snapshot {
        let signature = currentSignature()
        if let cache, signature == cachedSignature { return cache }
        let snapshot = readFromDisk()
        cache = snapshot
        cachedSignature = signature
        return snapshot
    }

    private func currentSignature() -> FileSignature? {
        var info = stat()
        guard stat(fileURL.path, &info) == 0 else { return nil }
        #if canImport(Darwin)
        let mtime = info.st_mtimespec
        #else
        let mtime = info.st_mtim
        #endif
        let modified = TimeInterval(mtime.tv_sec) + TimeInterval(mtime.tv_nsec) / 1e9
        return FileSignature(inode: UInt64(info.st_ino), size: UInt64(info.st_size), modified: modified)
    }

    private func readFromDisk() -> Snapshot {
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path) else { return Snapshot() }
        do {
            let data = try Data(contentsOf: fileURL)
            let snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
            return snapshot
        } catch {
            log.log("credentials read failed: \(error)")
            return Snapshot()
        }
    }

    private func write(_ snapshot: Snapshot) {
        cache = snapshot
        let fm = FileManager.default
        let dir = fileURL.deletingLastPathComponent()
        do {
            try fm.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let data = try JSONEncoder().encode(snapshot)
            try data.write(to: fileURL, options: [.atomic])
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            cachedSignature = currentSignature()
        } catch {
            log.log("credentials write failed: \(error)")
        }
    }
}
