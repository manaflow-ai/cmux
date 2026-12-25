import CmuxNextBrowser
import Foundation
import Testing

/// cmux#85919: after the update from classic cmux only the Default browser profile was left, and
/// the file said `records_migrated`, so nothing looked at classic's list again.
@Suite struct ClassicBrowserProfileMergeTests {
    private static let work = "0a1b2c3d-1111-4111-8111-aaaaaaaaaaaa"
    private static let personal = "0a1b2c3d-2222-4222-8222-bbbbbbbbbbbb"
    private static let zed = "0a1b2c3d-3333-4333-8333-cccccccccccc"

    /// An entry as classic's `JSONEncoder` wrote it: an uppercase UUID and a reference-date number.
    private static func entry(_ id: String, _ name: String, isDefault: Bool = false) -> String {
        #"{"id":"\#(id.uppercased())","displayName":"\#(name)","createdAt":784567890.25,"isBuiltInDefault":\#(isDefault)}"#
    }

    private static func list(_ entries: String...) -> Data { Data("[\(entries.joined(separator: ","))]".utf8) }

    private static let builtIn = entry("52B43C05-4A1D-45D3-8FD5-9EF94952E445", "Default", isDefault: true)
    /// Not in id order, so the order can only come from the list.
    private static let classic = list(builtIn, entry(zed, "Alpha"), entry(personal, "Personal"), entry(work, "Work"))

    /// A profile file in a folder of its own, removed after `body`.
    private static func withFile(_ json: String? = nil, _ body: (URL) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "cn-classic-profiles-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: "profiles.json")
        if let json { try Data(json.utf8).write(to: url) }
        try await body(url)
    }

    private static func load(_ url: URL, _ classic: Data?) async -> BrowserProfileBook {
        await BrowserProfileBookFile(url: url, classicProfiles: { classic }).load()
    }

    /// What 2.0 left on disk for the reporter.
    private static let alreadyUpdated = """
    {"imports_migrated":true,"pending_cleanup":[],"profiles":[{"id":"default","name":"Default","position":0}],
     "records_migrated":true,"workspace_defaults":{}}
    """

    @Test func aFirstLaunchTakesEveryClassicProfileWithItsNameOrderAndID() async throws {
        try await Self.withFile { url in
            let book = await Self.load(url, Self.classic)
            #expect(book.ordered.map(\.id) == ["default", Self.zed, Self.personal, Self.work])
            #expect(book.ordered.dropFirst().map(\.name) == ["Alpha", "Personal", "Work"])
            #expect(book.record(Self.work)?.engineProfile.rawValue == UUID(uuidString: Self.work), "the old WebKit store's id")
            #expect(book.pendingCleanup.isEmpty)
            #expect(book.recordsToCopy == book.ordered, "the first copy to the home daemon carries them")
            #expect(await Self.load(url, nil) == book, "saved before anything uses it")
        }
    }

    @Test func aFileAlreadyMarkedMigratedRecoversItsProfilesOnce() async throws {
        try await Self.withFile(Self.alreadyUpdated) { url in
            var book = await Self.load(url, Self.classic)
            #expect(book.ordered.map(\.id) == ["default", Self.zed, Self.personal, Self.work])
            #expect(book.recordsMigrated)
            #expect(book.needsRecordCopy)
            #expect(book.recordsToCopy.map(\.id) == [Self.zed, Self.personal, Self.work], "never the records the daemon owns")
            #expect(book.pendingCleanup.isEmpty)
            // An interrupted copy resumes at the next launch.
            #expect(await Self.load(url, Self.classic) == book)

            book.finishRecordCopy(book.recordsToCopy)
            #expect(!book.needsRecordCopy)
            try await BrowserProfileBookFile(url: url, classicProfiles: { nil }).save(book)
            #expect(await Self.load(url, Self.classic) == book, "a second launch adds nothing")
        }
    }

    @Test func aProfileDeletedAfterwardsStaysDeleted() async throws {
        try await Self.withFile(Self.alreadyUpdated) { url in
            let classic = Self.classic
            let file = BrowserProfileBookFile(url: url, classicProfiles: { classic })
            var book = await file.load()
            try book.delete(Self.personal)
            #expect(!book.recordsToCopy.contains { $0.id == Self.personal }, "nor does a waiting copy bring it back")
            try await file.save(book)
            #expect(await !file.load().contains(Self.personal))
            // Its data is gone too, so nothing but the memory of the id keeps it away.
            book.finishCleanup([Self.personal])
            try await file.save(book)
            let later = await file.load()
            #expect(!later.contains(Self.personal))
            #expect(later.contains(Self.work))
        }
    }

    @Test func aProfileAlreadyHereIsNeitherDuplicatedNorOverwritten() throws {
        var book = BrowserProfileBook()
        try book.create(id: Self.work, name: "My Work", color: nil, icon: "briefcase")
        let mine = book.record(Self.work)
        book.mergeClassic(ClassicBrowserProfileList(data: Self.classic))
        #expect(book.profiles.filter { $0.id == Self.work } == [mine])
        #expect(book.ordered.map(\.id) == ["default", Self.work, Self.zed, Self.personal])
    }

    @Test func aPendingDeletionIsNotUndone() throws {
        var book = BrowserProfileBook()
        try book.create(id: Self.work, name: "Work", color: nil, icon: nil)
        try book.delete(Self.work)
        book.mergeClassic(ClassicBrowserProfileList(data: Self.classic))
        #expect(!book.contains(Self.work))
        #expect(book.pendingCleanup == [Self.work])
        book.finishCleanup([Self.work])
        book.mergeClassic(ClassicBrowserProfileList(data: Self.classic))
        #expect(!book.contains(Self.work))
    }

    @Test(arguments: ["not json", #"{"profiles":[]}"#, ""])
    func anUnreadableListIsReadAgainLater(_ damaged: String) async throws {
        try await Self.withFile(Self.alreadyUpdated) { url in
            let before = try Data(contentsOf: url)
            #expect(ClassicBrowserProfileList(data: Data(damaged.utf8)).unreadable == 1)
            let book = await Self.load(url, Data(damaged.utf8))
            #expect(book.classicMerged.isEmpty)
            #expect(try Data(contentsOf: url) == before)
            #expect(await Self.load(url, Self.classic).profiles.count == 4)
        }
    }

    @Test func aDamagedEntryLeavesTheOthersAndStaysOpen() async throws {
        let partial = Self.list(Self.builtIn, #"{"id":"nonsense","displayName":"Alpha"}"#, "null", "7",
                                #"{"id":"\#(Self.personal.uppercased())","displayName":5}"#, Self.entry(Self.work, "Work"))
        try await Self.withFile { url in
            #expect(ClassicBrowserProfileList(data: partial).unreadable == 4)
            let book = await Self.load(url, partial)
            #expect(book.ordered.map(\.id) == ["default", Self.work])
            #expect(book.classicMerged == [Self.work])
            #expect(await Self.load(url, Self.classic).ordered.map(\.id) == ["default", Self.work, Self.zed, Self.personal])
        }
    }

    /// The home daemon refuses these names, and one refused create stops the whole copy.
    @Test func namesTheDaemonRefusesAreMadeStorable() throws {
        let family = "👨‍👩‍👧‍👦"
        let data = Self.list(Self.entry(Self.zed, #"\u0007 A\tB "#), Self.entry(Self.personal, "  "),
                             Self.entry(Self.work, String(repeating: family, count: 80)))
        let names = ClassicBrowserProfileList(data: data).profiles.map(\.name)
        #expect(names.first == "A B")
        #expect(names.dropFirst().first == "?")
        let long = try #require(names.last)
        #expect(long.count <= 64 && long.unicodeScalars.count <= 256 && long.hasPrefix(family))
    }

    @Test func aMacWithoutClassicWritesNothing() async throws {
        try await Self.withFile { url in
            #expect(await Self.load(url, nil) == BrowserProfileBook())
            #expect(!FileManager.default.fileExists(atPath: url.path))
        }
    }

    @Test func aDamagedProfileFileIsNotReplaced() async throws {
        try await Self.withFile("{") { url in
            #expect(await Self.load(url, Self.classic) == BrowserProfileBook())
            let left = try Data(contentsOf: url)
            #expect(left == Data("{".utf8))
        }
    }
}
