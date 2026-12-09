public import Foundation

/// Removes a deleted browser profile's Chromium data: its `Profile-<UUID>`
/// directory and every remote-localhost derived store `Profile-<UUID>-m-*`
/// (plans/cmux-next/data-model.md section 5). Run it only while Chromium has
/// not loaded that profile in this process (at launch, before CEF starts,
/// or for a profile no Chromium page used). WebKit data goes through
/// `WebKitProfileStore.removeData`.
public nonisolated struct BrowserProfileStorageCleanup: Sendable {
    public let chromiumRoot: URL

    /// The folder beside the root with copies of the stores (`CEFStoreBackup`), laid out like the root: a deleted
    /// profile's folders go from each copy too.
    public static let backupFolderName = "Chromium Backups"

    public init(chromiumRoot: URL) {
        self.chromiumRoot = chromiumRoot
    }

    /// Directory names of `id`'s Chromium stores among `names`.
    public static func chromiumDirectories(for id: String, in names: [String]) -> [String] {
        guard id != BrowserProfileRecord.defaultID, let profile = BrowserProfileRecord.engineProfile(for: id) else { return [] }
        let base = "Profile-" + profile.rawValue.uuidString
        return names.filter { $0 == base || $0.hasPrefix(base + "-m-") }
    }

    /// Removes the Chromium stores of `ids`; returns the ids whose data is
    /// gone (nothing left to remove). `default` and invalid ids are skipped.
    @discardableResult
    public func removeChromiumData(for ids: [String]) -> [String] {
        let manager = FileManager.default
        let names = (try? manager.contentsOfDirectory(atPath: chromiumRoot.path)) ?? []
        var removed: [String] = []
        for id in ids where id != BrowserProfileRecord.defaultID && BrowserProfileRecord.engineProfile(for: id) != nil {
            var failed = false
            for name in Self.chromiumDirectories(for: id, in: names) {
                do { try manager.removeItem(at: chromiumRoot.appending(path: name)) } catch { failed = true }
            }
            // Listed after the root's folders are gone: a copy that starts later finds no such profile, and one that
            // already copied it made its folder before this listing. A copy that cannot be cleaned never holds back
            // the profile's other data; only copy folders (their names start with the UTC time) are entered.
            let backups = chromiumRoot.deletingLastPathComponent().appending(path: Self.backupFolderName)
            for copy in (try? manager.contentsOfDirectory(atPath: backups.path)) ?? [] where copy.first?.isNumber == true {
                let folder = backups.appending(path: copy)
                let names = (try? manager.contentsOfDirectory(atPath: folder.path)) ?? []
                for name in Self.chromiumDirectories(for: id, in: names) { try? manager.removeItem(at: folder.appending(path: name)) }
            }
            if !failed { removed.append(id) }
        }
        return removed
    }
}
