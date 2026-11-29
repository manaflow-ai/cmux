import AppKit
import CmuxNextSettings
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// Files another app sends to a chat (the Send to cmux Chat service, an image opened with cmux): the
/// App holds them on the pane (``AgentPaneDroppedPaths/hold(external:claimed:)``), the page takes them
/// once (`chat.attach.external`) and adds them as a drop's, so its `chat.attach.dropped` and
/// `chat.attach.source` asks of kind `external` answer for them. `chat.composer.get` reads the
/// composer back in one shape (``AgentPaneModel/composerJSON(session:page:kept:)``).
@MainActor
struct AgentPaneAttachExternalTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    private static func model() -> AgentPaneModel {
        let model = AgentPaneModel(host: NoHost())
        model.hasHandshake = true
        model.onLocalPaths = { true }
        return model
    }

    private static func ask(_ model: AgentPaneModel, _ method: String, _ params: [String: Any] = [:]) async -> [String: Any] {
        await model.respond(to: AgentPaneRequest(body: ["method": method, "params": params]))
    }

    private static func files(_ reply: [String: Any]) -> [[String: Any]]? {
        (reply["value"] as? [String: Any])?["files"] as? [[String: Any]]
    }

    /// A PNG's first bytes in `Screenshot.png`, and a folder, in a fresh temporary folder.
    private static func sent() throws -> (image: URL, folder: URL) {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("external-\(UUID().uuidString)")
        let folder = base.appendingPathComponent("docs")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let image = base.appendingPathComponent("Screenshot.png")
        try Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]).write(to: image)
        return (image, folder)
    }

    @Test func decodesTheMethodAndKind() {
        #expect(AgentPaneRequest(body: ["method": "chat.attach.external"]) == .attachExternal)
        #expect(AgentPageOps.methods["chat.attach.external"] == "chat.attach.external")
        #expect(String(describing: AgentPaneRequest.attachExternal) == "attachExternal")
        #expect(AgentPaneRequest(body: ["method": "chat.attach.dropped", "params": ["kind": "external", "names": ["a.png"]]])
            == .attachDropped(.external, names: ["a.png"]))
    }

    @Test func thePageTakesTheHeldFilesOnceAsAnExternalGesture() async throws {
        let (image, folder) = try Self.sent()
        defer { try? FileManager.default.removeItem(at: image.deletingLastPathComponent()) }
        let model = Self.model()
        #expect(Self.files(await Self.ask(model, "chat.attach.external"))?.isEmpty == true)
        model.droppedPaths.hold(external: [image, folder], claimed: "com.apple.Preview")
        #expect(!model.transport.gestures.isAvailable)

        let files = try #require(Self.files(await Self.ask(model, "chat.attach.external")))
        // A folder is no file the page can add.
        #expect(files.count == 1)
        #expect(files.first?["name"] as? String == "Screenshot.png")
        #expect(files.first?["type"] as? String == "image/png")
        let bytes = try Data(contentsOf: image)
        #expect((files.first?["data"] as? String).flatMap { Data(base64Encoded: $0) } == bytes)
        // Taken once.
        #expect(Self.files(await Self.ask(model, "chat.attach.external"))?.isEmpty == true)

        // The page's asks for them answer as for a drop: where it is, and the app it came from.
        let dropped = await Self.ask(model, "chat.attach.dropped", ["kind": "external", "names": ["Screenshot.png"]])
        let items = try #require((dropped["value"] as? [String: Any])?["items"] as? [[String: Any]])
        #expect(items.compactMap { $0["path"] as? String } == [image.path])
        #expect(model.droppedPaths.source(.external, names: ["Screenshot.png"])?.claimed == "com.apple.Preview")
        // Its upload credit only: no grant for page script to spend.
        #expect(model.transport.gestures.consumeUpload())
        #expect(!model.transport.gestures.consume())
    }

    @Test func filesSentBeforeThePageTakesThemGoTogether() throws {
        let paths = AgentPaneDroppedPaths()
        let first = URL(fileURLWithPath: "/tmp/a.png"), second = URL(fileURLWithPath: "/tmp/b.png")
        paths.hold(external: [first], claimed: nil)
        paths.hold(external: [second], claimed: "com.apple.Preview")
        let held = try #require(paths.takeExternal())
        #expect(held.urls == [first, second])
        #expect(held.claimed == "com.apple.Preview")
        #expect(paths.takeExternal() == nil)
        // Another chat in the pane never gets them.
        paths.hold(external: [first], claimed: nil)
        paths.clearForSessionChange()
        #expect(paths.takeExternal() == nil)
    }

    @Test func theReadbackIsOneShapeFromThePageOrTheKeptChips() {
        let page: JSONValue = .object([
            "text": .string("what is this"),
            "attachments": .array([.object(["name": .string("Screenshot.png"), "mimeType": .string("image/png"),
                                            "bytes": .number(1234), "source": .string("Screenshot")])]),
        ])
        #expect(AgentPaneModel.composerJSON(session: "s1", page: page, kept: []) == .object([
            "session": .string("s1"),
            "attachments": .array([.object(["name": .string("Screenshot.png"), "mimeType": .string("image/png"),
                                            "bytes": .number(1234), "source": .string("Screenshot")])]),
            "text": .string("what is this"),
            "start_refused": .null,
        ]))
        // A refused start's reason passes through from the page (externalAttach.ts `start_refused`).
        let refused: JSONValue = .object([
            "text": .string("Customize cmux: x"), "attachments": .array([]),
            "start_refused": .object(["error": .string("trust_required: not trusted"), "at": .number(1000)]),
        ])
        #expect(AgentPaneModel.composerJSON(session: nil, page: refused, kept: []) == .object([
            "session": .null, "attachments": .array([]), "text": .string("Customize cmux: x"),
            "start_refused": .object(["error": .string("trust_required: not trusted"), "at": .number(1000)]),
        ]))
        let kept = [AgentPaneWakeState.Attachment(id: "1", kind: "image", name: "a.png", mimeType: "image/png", size: 10,
                                                  source: AttachmentSource(name: "Preview"))]
        #expect(AgentPaneModel.composerJSON(session: nil, page: nil, kept: kept) == .object([
            "session": .null,
            "attachments": .array([.object(["name": .string("a.png"), "mimeType": .string("image/png"),
                                            "bytes": .number(10), "source": .string("Preview")])]),
            "text": .string(""),
            "start_refused": .null,
        ]))
    }

    /// Send to cmux Chat takes the image files Finder selected, and keeps a picture's bytes under
    /// Chat Uploads as a file the route can hand on.
    /// A file another app names is read only when it is a regular file within the limit: a symlink
    /// (to a file cmux may read and the other app may not), a folder or a file over the limit gives
    /// nothing (Daybreak nightly cmux-app-41).
    @Test nonisolated func anExternalFileIsReadOnlyWhenItIsARegularFileNotASymlink() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("external-\(UUID().uuidString)")
        let folder = base.appendingPathComponent("docs")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let png = Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])
        let image = base.appendingPathComponent("Screenshot.png")
        try png.write(to: image)
        #expect(AgentPaneModel.readExternalRegularFile(image, limit: 64) == png)
        #expect(AgentPaneModel.externalFile(image)?.type == "image/png")
        let secret = image.deletingLastPathComponent().appendingPathComponent("secret.txt")
        try Data("secret".utf8).write(to: secret)
        let link = image.deletingLastPathComponent().appendingPathComponent("Looks Like.png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: secret)
        #expect(AgentPaneModel.readExternalRegularFile(link, limit: 64) == nil)
        #expect(AgentPaneModel.externalFile(link) == nil)
        #expect(AgentPaneModel.readExternalRegularFile(folder, limit: 64) == nil)
        #expect(AgentPaneModel.readExternalRegularFile(image, limit: png.count - 1) == nil)
        let empty = image.deletingLastPathComponent().appendingPathComponent("Empty.png")
        try Data().write(to: empty)
        #expect(AgentPaneModel.readExternalRegularFile(empty, limit: 64) == Data())
    }

    @Test func theServiceTakesImageFilesAndKeepsAPicture() async throws {
        #expect(AgentPaneDroppedPaths.imageFiles(["/tmp/a.png", "/tmp/b.txt", "/tmp/c.HEIC", "/tmp/docs"]).map(\.path)
            == ["/tmp/a.png", "/tmp/c.HEIC"])
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("uploads-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let written = await AgentPaneDroppedPaths.save(Data([3]), ext: "png", in: ChatUploadFolders(root: root))
        let saved = try #require(written)
        #expect(saved.lastPathComponent == "Image.png")
        #expect(saved.path.hasPrefix(root.path))
        #expect(try Data(contentsOf: saved) == Data([3]))
    }

    /// The push for held files waits for the page's client, and goes again each time the client is
    /// ready while the files are still held: a command sent to a page whose connection then restarts
    /// is lost, and the opened image waited for the next file sent (screenshot-into-chat probe, open
    /// door). Once the page takes them, a later reconnect sends nothing.
    @Test func heldFilesAreSentAgainOnEachReadyClientUntilTaken() async {
        let model = Self.model()
        var ran = 0
        model.sendHeldExternal = { ran += 1 }
        _ = await Self.ask(model, "pane.clientReady", ["ready": true])
        #expect(ran == 0)
        model.droppedPaths.hold(external: [URL(fileURLWithPath: "/tmp/a.png")], claimed: nil)
        _ = await Self.ask(model, "pane.clientReady", ["ready": false])
        #expect(ran == 0)
        _ = await Self.ask(model, "pane.clientReady", ["ready": true])
        #expect(ran == 1)
        _ = await Self.ask(model, "pane.clientReady", ["ready": false])
        _ = await Self.ask(model, "pane.clientReady", ["ready": true])
        #expect(ran == 2)
        _ = await Self.ask(model, "chat.attach.external")
        #expect(!model.droppedPaths.holdsExternal)
        _ = await Self.ask(model, "pane.clientReady", ["ready": true])
        #expect(ran == 2)
    }

    /// Whether this process reaches a pasteboard server: a fleet test step often does not, and there
    /// every write fails and every read returns nil (as `AttachmentSourceTests` finds).
    nonisolated private static let hasPasteboard: Bool = {
        let board = NSPasteboard(name: NSPasteboard.Name("cmux-external-probe-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents()
        return board.setString("probe", forType: .string) && board.string(forType: .string) == "probe"
    }()

    /// Without image files the Service takes a picture's bytes, PNG first, else TIFF.
    @Test(.enabled(if: hasPasteboard, "needs a pasteboard server")) func theServiceReadsAPicturePNGFirst() throws {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("external-image-data-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        #expect(AgentPaneDroppedPaths.imageData(on: pasteboard) == nil)
        pasteboard.setData(Data([1, 2]), forType: .tiff)
        #expect(AgentPaneDroppedPaths.imageData(on: pasteboard)?.ext == "tiff")
        pasteboard.setData(Data([3]), forType: .png)
        let picture = try #require(AgentPaneDroppedPaths.imageData(on: pasteboard))
        #expect(picture.data == Data([3]) && picture.ext == "png")
    }

    /// Files that come while a new chat opens for earlier ones join them: one new chat, not two;
    /// a chat that could not start leaves nothing waiting.
    /// The chat that took files answers when it took them, so the screenshot-into-chat probe times a door from
    /// the app's stamp, not its 250 ms reads of the composer.
    @Test func theReadbackOfTheChatThatTookFilesCarriesWhenItTookThem() {
        let at = Date(timeIntervalSince1970: 1_795_350_000.25)
        let state = AgentPaneExternalAttach.stamped(AgentPaneExternalAttach.noComposer, attachedAt: at)
        #expect(state.objectValue?["attached_at_ms"] == .number(1_795_350_000_250))
        #expect(state.objectValue?["attachments"] == .array([]))
        #expect(AgentPaneExternalAttach.stamped(AgentPaneExternalAttach.noComposer, attachedAt: nil) == AgentPaneExternalAttach.noComposer)
        #expect(AgentPaneExternalAttach.stamped(.null, attachedAt: at) == .null)
    }

    @Test func filesWhileANewChatOpensJoinIt() {
        let route = AgentPaneExternalAttach()
        var opened = 0
        let open: (@escaping @MainActor (AgentPaneView?) -> Void) -> Bool = { _ in
            opened += 1
            return true
        }
        route.attach([URL(fileURLWithPath: "/tmp/a.png")], claimed: nil, target: nil, openChat: open, show: { _ in })
        route.attach([URL(fileURLWithPath: "/tmp/b.png")], claimed: nil, target: nil, openChat: open, show: { _ in })
        #expect(opened == 1)
        #expect(route.waitsForChat)
        let refused = AgentPaneExternalAttach()
        refused.attach([URL(fileURLWithPath: "/tmp/a.png")], claimed: nil, target: nil, openChat: { _ in false }, show: { _ in })
        #expect(!refused.waitsForChat)
    }
<<<<<<< ours

    @Test func aCaptureHasNoStaleSessionButComposerHistoryRemains() throws {
        let old = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost(), sessionId: "old-session"),
                                             source: .bundled(URL(filePath: "/dev/null"))))
        let route = AgentPaneExternalAttach()
        route.attach([URL(fileURLWithPath: "/tmp/old.png")], claimed: nil, target: old, openChat: { _ in false }, show: { _ in })

        let newFile = URL(fileURLWithPath: "/tmp/new.png")
        route.attach([newFile], claimed: nil, target: nil, openChat: { _ in false }, show: { _ in })
        #expect(route.waitingFiles == [newFile])
        #expect(route.session(for: newFile) == nil)
        #expect(route.session(for: URL(fileURLWithPath: "/tmp/old.png")) == "old-session")
    }

    /// Files whose chat never came, or was not made, are not lost: they go with the next files (the
    /// open door's image after a cold launch, then the service's). A chat opened for files that have
    /// since gone with a later one takes none.
    @Test func filesWhoseChatNeverCameGoWithTheNextOnes() {
        var clock = ContinuousClock.now
        let route = AgentPaneExternalAttach(now: { clock })
        var callbacks: [@MainActor (AgentPaneView?) -> Void] = []
        let open: (@escaping @MainActor (AgentPaneView?) -> Void) -> Bool = { made in
            callbacks.append(made)
            return true
        }
        let a = URL(fileURLWithPath: "/tmp/shot-open.png"), b = URL(fileURLWithPath: "/tmp/shot-service.png")
        let c = URL(fileURLWithPath: "/tmp/shot-share.png")
        route.attach([a], claimed: nil, target: nil, openChat: open, show: { _ in })
        clock += AgentPaneExternalAttach.openingLimit + .seconds(5)
        route.attach([b], claimed: nil, target: nil, openChat: open, show: { _ in })
        #expect(callbacks.count == 2)
        #expect(route.waitingFiles == [a, b])
        callbacks[0](nil) // the first chat's late failure leaves the files to the second
        #expect(route.waitingFiles == [a, b] && route.waitsForChat)
        callbacks[1](nil) // not made: kept for the next files
        #expect(!route.waitsForChat && route.waitingFiles == [a, b])
        route.attach([c], claimed: nil, target: nil, openChat: open, show: { _ in })
        #expect(callbacks.count == 3 && route.waitingFiles == [a, b, c])
        let refused = AgentPaneExternalAttach()
        refused.attach([a], claimed: nil, target: nil, openChat: { _ in false }, show: { _ in })
        #expect(!refused.waitsForChat && refused.waitingFiles == [a])
    }
    /// Files whose new chat was not made go again on their own (``AgentPaneExternalAttach/retry``),
    /// not only with the next door's file: the open door's image on a cold launch was "late" on two of
    /// three runners (held: 1 stranded). After ``AgentPaneExternalAttach/retryLimit`` retries they wait for the next.
    @Test func strandedFilesGoAgainOnTheirOwnUntilTheRetriesEnd() async {
        let route = AgentPaneExternalAttach(now: { .now }, clock: InstantClock())
        var sent: [[URL]] = []
        route.retry = { urls, claimed in
            sent.append(urls)
            route.attach(urls, claimed: claimed, target: nil, openChat: { made in made(nil); return true }, show: { _ in })
        }
        let a = URL(fileURLWithPath: "/tmp/shot-open.png")
        route.attach([a], claimed: nil, target: nil, openChat: { made in made(nil); return true }, show: { _ in })
        for _ in 0..<50 where sent.count < AgentPaneExternalAttach.retryLimit { await Task.yield() }
        for _ in 0..<20 { await Task.yield() }
        #expect(sent == Array(repeating: [a], count: AgentPaneExternalAttach.retryLimit))
        #expect(route.waitingFiles == [a] && !route.waitsForChat)

        // A chat made on the retry takes them.
        let made = AgentPaneExternalAttach(now: { .now }, clock: InstantClock())
        var tries = 0
        made.retry = { urls, claimed in
            made.attach(urls, claimed: claimed, target: nil, openChat: { _ in tries += 1; return true }, show: { _ in })
        }
        made.attach([a], claimed: nil, target: nil, openChat: { _ in false }, show: { _ in })
        for _ in 0..<50 where tries == 0 { await Task.yield() }
        #expect(tries == 1 && made.waitsForChat && made.waitingFiles == [a])
    }

    /// A file that has not reached a composer reads back where it waits: parked in the App before
    /// this route (and why), in a new chat whose tab has not answered (and for how long), or stranded.
    @Test func theReadbackSaysWhereAFileWaits() async {
        var clock = ContinuousClock.now
        let route = AgentPaneExternalAttach(now: { clock })
        let idle = await route.composerState(focused: nil)
        #expect(idle.objectValue?["waiting"] == .object(["parked": .number(0), "parked_why": .null, "opening": .number(0),
                                                         "opening_ms": .null, "stranded": .number(0)]))
        route.parked(files: 1, why: "home shown")
        route.parked(files: 0, why: "no pane")
        route.attach([URL(fileURLWithPath: "/tmp/shot-open.png")], claimed: nil, target: nil, openChat: { _ in true }, show: { _ in })
        clock += .milliseconds(2500)
        let waiting = await route.composerState(focused: nil).objectValue?["waiting"]?.objectValue
        #expect(waiting?["parked"] == .number(1) && waiting?["parked_why"] == .string("home shown"))
        #expect(waiting?["opening"] == .number(1) && waiting?["opening_ms"] == .number(2500))
        #expect(AgentPaneExternalAttach.with(.null, waiting: .object([:])) == .null)
        route.parked(files: nil)
        #expect(route.waiting.objectValue?["parked"] == .number(0) && route.waiting.objectValue?["parked_why"] == .null)
    }
}

/// A clock whose sleeps end at once (still cancellable), for retries that should not wait in a test.
nonisolated private struct InstantClock: Clock {
    nonisolated struct Instant: InstantProtocol {
        var offset: Duration
        func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
    }

    var now: Instant { Instant(offset: .zero) }
    var minimumResolution: Duration { .nanoseconds(1) }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws { try Task.checkCancellation() }
=======

    @Test func aCaptureHasNoStaleSessionButComposerHistoryRemains() throws {
        let old = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost(), sessionId: "old-session"),
                                             source: .bundled(URL(filePath: "/dev/null"))))
        let route = AgentPaneExternalAttach()
        route.attach([URL(fileURLWithPath: "/tmp/old.png")], claimed: nil, target: old, openChat: { _ in false }, show: { _ in })

        let newFile = URL(fileURLWithPath: "/tmp/new.png")
        route.attach([newFile], claimed: nil, target: nil, openChat: { _ in false }, show: { _ in })
        #expect(route.waitingFiles == [newFile])
        #expect(route.session(for: newFile) == nil)
        #expect(route.session(for: URL(fileURLWithPath: "/tmp/old.png")) == "old-session")
    }

    /// Files whose chat never came, or was not made, are not lost: they go with the next files (the
    /// open door's image after a cold launch, then the service's). A chat opened for files that have
    /// since gone with a later one takes none.
    @Test func filesWhoseChatNeverCameGoWithTheNextOnes() {
        var clock = ContinuousClock.now
        let route = AgentPaneExternalAttach(now: { clock })
        var callbacks: [@MainActor (AgentPaneView?) -> Void] = []
        let open: (@escaping @MainActor (AgentPaneView?) -> Void) -> Bool = { made in
            callbacks.append(made)
            return true
        }
        let a = URL(fileURLWithPath: "/tmp/shot-open.png"), b = URL(fileURLWithPath: "/tmp/shot-service.png")
        let c = URL(fileURLWithPath: "/tmp/shot-share.png")
        route.attach([a], claimed: nil, target: nil, openChat: open, show: { _ in })
        clock += AgentPaneExternalAttach.openingLimit + .seconds(5)
        route.attach([b], claimed: nil, target: nil, openChat: open, show: { _ in })
        #expect(callbacks.count == 2)
        #expect(route.waitingFiles == [a, b])
        callbacks[0](nil) // the first chat's late failure leaves the files to the second
        #expect(route.waitingFiles == [a, b] && route.waitsForChat)
        callbacks[1](nil) // not made: kept for the next files
        #expect(!route.waitsForChat && route.waitingFiles == [a, b])
        route.attach([c], claimed: nil, target: nil, openChat: open, show: { _ in })
        #expect(callbacks.count == 3 && route.waitingFiles == [a, b, c])
        let refused = AgentPaneExternalAttach()
        refused.attach([a], claimed: nil, target: nil, openChat: { _ in false }, show: { _ in })
        #expect(!refused.waitsForChat && refused.waitingFiles == [a])
    }
    /// A file that has not reached a composer reads back where it waits: parked in the App before
    /// this route (and why), in a new chat whose tab has not answered (and for how long), or stranded.
    @Test func theReadbackSaysWhereAFileWaits() async {
        var clock = ContinuousClock.now
        let route = AgentPaneExternalAttach(now: { clock })
        let idle = await route.composerState(focused: nil)
        #expect(idle.objectValue?["waiting"] == .object(["parked": .number(0), "parked_why": .null, "opening": .number(0),
                                                         "opening_ms": .null, "stranded": .number(0)]))
        route.parked(files: 1, why: "home shown")
        route.parked(files: 0, why: "no pane")
        route.attach([URL(fileURLWithPath: "/tmp/shot-open.png")], claimed: nil, target: nil, openChat: { _ in true }, show: { _ in })
        clock += .milliseconds(2500)
        let waiting = await route.composerState(focused: nil).objectValue?["waiting"]?.objectValue
        #expect(waiting?["parked"] == .number(1) && waiting?["parked_why"] == .string("home shown"))
        #expect(waiting?["opening"] == .number(1) && waiting?["opening_ms"] == .number(2500))
        #expect(AgentPaneExternalAttach.with(.null, waiting: .object([:])) == .null)
        route.parked(files: nil)
        #expect(route.waiting.objectValue?["parked"] == .number(0) && route.waiting.objectValue?["parked_why"] == .null)
    }
>>>>>>> theirs
}
