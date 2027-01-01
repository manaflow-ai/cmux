@testable import CmuxNextApp
import CmuxNextBrowser
import CmuxNextDaemon
import Foundation
import Testing

/// cmux#85919: someone who updated before the fix has a file marked `records_migrated` and a home
/// daemon without classic's profiles. The daemon gets those, and only those.
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct ClassicBrowserProfileCopyTests {
    @Test func anUpdatedMacCopiesOnlyTheClassicProfilesToTheDaemon() async throws {
        let renamed = UUID().uuidString.lowercased(), gone = UUID().uuidString.lowercased(), classic = UUID().uuidString.lowercased()
        let directory = FileManager.default.temporaryDirectory.appending(path: "cn-classic-copy-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        // The file's own copies are old: the daemon renamed one profile and deleted the other since.
        var book = BrowserProfileBook()
        try book.create(id: renamed, name: "Old Name", color: nil, icon: nil)
        try book.create(id: gone, name: "Gone", color: nil, icon: nil)
        book.finishRecordCopy(book.recordsToCopy)
        let entry = #"[{"id":"\#(classic.uppercased())","displayName":"Work","createdAt":0,"isBuiltInDefault":false}]"#
        book.mergeClassic(ClassicBrowserProfileList(data: Data(entry.utf8)))
        try await BrowserProfileBookFile(url: directory.appending(path: "profiles.json"), classicProfiles: { nil }).save(book)

        try await PinnedPageTests.withApp { services, connection in
            _ = try await connection.createBrowserProfile(CreateBrowserProfileRequest(id: renamed, name: "New Name"))
            let profiles = services.browserProfiles
            profiles.load(directory: directory)
            try await PinnedPageTests.until({ profiles.isLoaded && !profiles.book.needsRecordCopy && profiles.isKnown(classic) },
                                            report: { "profiles \(profiles.ordered)" })
            #expect(profiles.usesDaemonRecords)
            #expect(profiles.ordered.map(\.id) == ["default", renamed, classic])
            #expect(profiles.record(classic)?.name == "Work")
            #expect(profiles.record(renamed)?.name == "New Name")
            #expect(profiles.book.pendingCleanup.isEmpty)
            await profiles.flush()
        }
    }
}
