import Foundation
import Testing
@testable import CmuxMobileShare

/// The Share extension hands photos, videos and files to the app through the App Group: a job is
/// seen only once it is finished, is taken once, and its files move out of the shared space.
@Suite struct ShareInboxTests {
    let root: URL
    let inbox: ShareInbox
    let store: ShareJobStore
    let terminal = ShareDestination(id: "terminal:mac:ws:tab", kind: .terminal, title: "zsh", workspaceTitle: "cmux",
                                    macID: "mac", macName: "Studio", workspaceID: "ws", tabID: "tab")

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("share-inbox-\(UUID().uuidString)", isDirectory: true)
        inbox = ShareInbox(groupDirectory: root.appendingPathComponent("group"))
        store = ShareJobStore(directory: root.appendingPathComponent("app"))
    }

    func source(_ name: String, bytes: Int) throws -> URL {
        let url = root.appendingPathComponent("source", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let file = url.appendingPathComponent(name)
        try Data(repeating: 7, count: bytes).write(to: file)
        return file
    }

    /// Several photos and a video in one share: each keeps its own file, even with equal names.
    @Test func aMultiItemShareKeepsEveryItem() throws {
        let id = UUID()
        let photo = try source("IMG_0001.HEIC", bytes: 10)
        let movie = try source("IMG_0002.MOV", bytes: 5000)
        let first = try inbox.adopt(photo, named: "IMG_0001.HEIC", into: id)
        let second = try inbox.adopt(photo, named: "IMG_0001.HEIC", into: id)
        let third = try inbox.adopt(movie, named: "IMG_0002.MOV", into: id)
        #expect(first == "IMG_0001.HEIC")
        #expect(second == "IMG_0001 2.HEIC")
        let job = ShareJob(id: id, userID: "u1", destination: terminal, text: "look at these", items: [
            .init(kind: .image, name: "IMG_0001.HEIC", file: first, uti: "public.heic", byteCount: 10),
            .init(kind: .image, name: "IMG_0001.HEIC", file: second, uti: "public.heic", byteCount: 10),
            .init(kind: .video, name: "IMG_0002.MOV", file: third, uti: "com.apple.quicktime-movie", byteCount: 5000),
        ], createdAt: Date(timeIntervalSince1970: 1_800_000_000)) // whole milliseconds: the inbox's JSON keeps no finer time
        try inbox.commit(job)
        let claimed = try #require(inbox.claim(id, into: store))
        #expect(claimed == job)
        #expect(claimed.byteCount == 5020)
        for item in claimed.items {
            let file = try #require(store.file(of: item, in: claimed))
            #expect(FileManager.default.fileExists(atPath: file.path))
        }
        #expect(!FileManager.default.fileExists(atPath: inbox.folder(id).path), "the files left the App Group")
    }

    /// A share the extension is still writing (no job.json yet) is not taken.
    @Test func anUnfinishedShareWaits() throws {
        let id = UUID()
        _ = try inbox.write(Data("x".utf8), named: "note.txt", into: id)
        #expect(inbox.pending().isEmpty)
        #expect(inbox.claim(id, into: store) == nil)
        #expect(FileManager.default.fileExists(atPath: inbox.folder(id).path))
    }

    /// A folder left by an extension that was killed goes after an hour; a fresh one stays.
    @Test func anAbandonedShareIsRemoved() throws {
        let id = UUID()
        _ = try inbox.write(Data("x".utf8), named: "note.txt", into: id)
        _ = inbox.pending(now: Date().addingTimeInterval(ShareLimits.abandonedAge - 60))
        #expect(FileManager.default.fileExists(atPath: inbox.folder(id).path))
        _ = inbox.pending(now: Date().addingTimeInterval(ShareLimits.abandonedAge + 60))
        #expect(!FileManager.default.fileExists(atPath: inbox.folder(id).path))
    }

    /// A job is taken once: the second claim (another drain) gets nothing.
    @Test func aShareIsTakenOnce() throws {
        let job = ShareJob(userID: "u1", destination: .chief(), text: "hello", items: [])
        try inbox.commit(job)
        #expect(inbox.claimAll(into: store).map(\.id) == [job.id])
        #expect(inbox.claimAll(into: store).isEmpty)
        #expect(store.all().map(\.id) == [job.id], "kept in the app until sent")
        store.remove(job.id)
        #expect(store.all().isEmpty)
    }

    /// Jobs come out oldest first; one waiting longer than a week for its Mac is dropped.
    @Test func sharesComeOldestFirstAndExpire() throws {
        let now = Date()
        let old = ShareJob(userID: "u1", destination: .chief(), text: "old", items: [], createdAt: now.addingTimeInterval(-60))
        let new = ShareJob(userID: "u1", destination: .chief(), text: "new", items: [], createdAt: now)
        let stale = ShareJob(userID: "u1", destination: .chief(), text: "stale", items: [], createdAt: now.addingTimeInterval(-ShareLimits.maxAge - 1))
        for job in [new, stale, old] { try inbox.commit(job) }
        #expect(inbox.pending(now: now).map(\.text) == ["old", "new"])
        #expect(!FileManager.default.fileExists(atPath: inbox.folder(stale.id).path))
    }

    /// An item naming a path outside its folder is refused at commit, and never read by the app.
    @Test func anItemCannotNameAnotherPath() throws {
        let job = ShareJob(userID: "u1", destination: terminal, text: "", items: [
            .init(kind: .file, name: "passwd", file: "../../etc/passwd", uti: "public.data", byteCount: 1),
        ])
        #expect(throws: ShareFileName.Refused.self) { try inbox.commit(job) }
        #expect(store.file(of: job.items[0], in: job) == nil)
        #expect(ShareFileName.safe("../.hidden/x:y") == "-.hidden-x-y")
        #expect(!ShareFileName.safe(".env").hasPrefix("."))
        #expect(ShareFileName.safe("job.json") == "Shared")
    }

    @Test func signOutRemovesEverything() throws {
        let space = ShareSpace(directory: root.appendingPathComponent("group"))
        try space.inbox.commit(ShareJob(userID: "u1", destination: .chief(), text: "hi", items: []))
        try space.snapshot.write(ShareSnapshot(account: .ready, userID: "u1", macs: [], destinations: [.chief()]))
        space.recents.record(ShareDestination.chiefID)
        space.removeAll()
        #expect(space.inbox.pending().isEmpty)
        #expect(space.snapshot.read() == nil)
        #expect(space.recents.read().ids.isEmpty)
    }
}
