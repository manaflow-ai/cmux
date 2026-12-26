import AppKit
import CmuxNextCompat
@testable import CmuxNextRemoteLayerPane
import CmuxNextTestSupport
import CmuxNextWakeupsTestSupport
import CmuxRemoteLayerWire
import Darwin
import Testing

/// An any-content pane's session against a stand-in helper: a socket pair the test speaks the protocol on, and exits
/// the test reports. No helper process runs, so each state (starting, running, not responding, crashed, quit, paused)
/// is reached on purpose, and cmux's side is what is tested.
@MainActor @Suite(.serialized, .closesItsWindows)
struct RemoteLayerPaneSessionTests {
    /// The helper's end of the pane: what cmux sent, and a way to answer.
    nonisolated final class StandInHelper: Sendable {
        private let received = Mutex<[RemoteLayerMessage]>([])
        private let closed = Mutex<RemoteLayerChannel.CloseReason?>(nil)
        private let channel = Mutex<RemoteLayerChannel?>(nil)
        let fd: Int32

        init(fd: Int32) {
            self.fd = fd
        }

        func open() {
            let made = RemoteLayerChannel(fd: fd, queue: DispatchQueue(label: "test.helper"), onMessage: { [weak self] message in
                self?.received.withLock { $0.append(message) }
            }, onClose: { [weak self] reason in
                self?.closed.withLock { $0 = reason }
            })
            channel.withLock { $0 = made }
        }

        var messages: [RemoteLayerMessage] { received.withLock { $0 } }
        var closeReason: RemoteLayerChannel.CloseReason? { closed.withLock { $0 } }

        func send(_ message: RemoteLayerMessage) {
            _ = channel.withLock { $0?.send(message) }
        }

        /// Raw bytes, for a helper that breaks the protocol.
        func write(_ text: String) {
            _ = text.withCString { Darwin.write(fd, $0, strlen($0)) }
        }

        func close() {
            channel.withLock { $0?.close() }
        }
    }

    /// Hands out a socket pair per start; exits are reported by the test.
    nonisolated final class StandInLauncher: RemoteLayerHelperLaunching {
        enum Refusal: Error { case refused }
        private let state = Mutex<(helpers: [StandInHelper], exits: [pid_t: @Sendable (RemoteLayerHelperExit) -> Void], refuse: Bool)>(([], [:], false))
        let pid: pid_t
        /// The build each start reports as in Preview (nil: one the person uses).
        let preview: RemoteLayerHelperSigner?
        /// Whether that build's code is reported as not sealed.
        let previewNotSealed: Bool
        /// What a refused start throws (``refuseStarts()``).
        private let refusal = Mutex<(any Error)?>(nil)
        private let kept = Mutex<(any Sendable)?>(nil)

        /// The app each start reports its code is (nil: a bare executable).
        let app: String?
        /// Which helper each start reports it is, and what it may use of cmux.
        let standing: RemoteLayerHelperStanding

        /// `pid` 0 is an attached helper (no process); another pid is only reported, never signalled by the test.
        init(pid: pid_t = 0, preview: RemoteLayerHelperSigner? = nil, previewNotSealed: Bool = false, app: String? = nil, standing: RemoteLayerHelperStanding = .init()) {
            self.pid = pid
            self.standing = standing
            self.preview = preview
            self.previewNotSealed = previewNotSealed
            self.app = app
        }

        /// Keeps `object` as long as this launcher, so as long as its runtime: a runtime holds its panes weakly.
        func keep(_ object: any Sendable) { kept.withLock { $0 = object } }

        /// Every start from now on throws `error`, as the real launcher refuses code the person has not added.
        func refuse(with error: any Error) { refusal.withLock { $0 = error } }
        /// Starts succeed again.
        func accept() { refusal.withLock { $0 = nil } }

        var helpers: [StandInHelper] { state.withLock { $0.helpers } }
        func refuseStarts() { state.withLock { $0.refuse = true } }
        /// The person's word each start carried (``RemoteLayerPaneSession/start(_:once:)``), in order.
        var onces: [RemoteLayerHelperSigner?] { started.withLock { $0 } }
        private let started = Mutex<[RemoteLayerHelperSigner?]>([])

        func start(_ source: RemoteLayerHelperSource, once: RemoteLayerHelperSigner?) async throws -> RemoteLayerHelperHandle {
            started.withLock { $0.append(once) }
            if state.withLock({ $0.refuse }) { throw Refusal.refused }
            if let error = refusal.withLock({ $0 }) { throw error }
            var pair: [Int32] = [-1, -1]
            guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw Refusal.refused }
            let helper = StandInHelper(fd: pair[1])
            helper.open()
            state.withLock { $0.helpers.append(helper) }
            return RemoteLayerHelperHandle(fd: pair[0], pid: pid, preview: preview, previewNotSealed: previewNotSealed, app: app, standing: standing)
        }

        func watchExit(of pid: pid_t, ended: @escaping @Sendable (RemoteLayerHelperExit) -> Void) {
            state.withLock { $0.exits[pid] = ended }
        }

        func exit(_ exit: RemoteLayerHelperExit) {
            let ended = state.withLock { $0.exits.removeValue(forKey: pid) }
            ended?(exit)
        }
    }

    static let source = RemoteLayerHelperSource.launch(path: "/Applications/Stand In.app", arguments: ["--flag"])

    /// The session's view in a window, so it can say hello (the first message needs the pane's size and place).
    static func host(_ session: RemoteLayerPaneSession) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 320), styleMask: [.borderless],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false // ARC owns it; `close()` must not release it again
        session.view.frame = NSRect(x: 0, y: 0, width: 480, height: 320)
        window.contentView?.addSubview(session.view)
        return window
    }

    static func until(_ condition: @MainActor () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("timed out", sourceLocation: sourceLocation)
                return
            }
            try await Task.sleep(for: .milliseconds(10)) // test: polls a condition, with a deadline
        }
    }

    /// A session whose stand-in helper is connected and has said hello back.
    static func running(_ launcher: StandInLauncher, clock: any Clock<Duration> = ContinuousClock())
        async throws -> (RemoteLayerPaneSession, StandInHelper, NSWindow) {
        let session = RemoteLayerPaneSession(source: source, launcher: launcher, clock: clock)
        let window = host(session)
        try await until { launcher.helpers.count == 1 }
        let helper = try #require(launcher.helpers.first)
        try await until { helper.messages.contains { $0.type == "hello" } }
        helper.send(.ready(.init(pid: 42, name: "Stand In")))
        // As an SDK helper answers `hello`: it drew the pane's size, then names its context.
        helper.send(.resized(.init(width: 480, height: 320)))
        helper.send(.context(.init(id: 77)))
        try await until { session.phase == .running }
        return (session, helper, window)
    }

    @Test func aRestoredPaneWaitsForThePerson() async throws {
        let launcher = StandInLauncher()
        let session = RemoteLayerPaneSession(source: Self.source, restored: true, launcher: launcher)
        #expect(session.phase == .paused)
        #expect(session.view.statusState == "paused")
        try await Task.sleep(for: .milliseconds(50)) // test: proves nothing starts by itself
        #expect(launcher.helpers.isEmpty)
        session.start()
        #expect(session.phase == .starting)
        try await Self.until { launcher.helpers.count == 1 }
    }

    @Test func anEmptyPaneStartsNothing() {
        let session = RemoteLayerPaneSession(source: nil, launcher: StandInLauncher())
        #expect(session.phase == .empty)
        #expect(session.view.statusState == "empty")
    }

    @Test func helloCarriesThePaneAndTheContextShowsIt() async throws {
        let launcher = StandInLauncher()
        let (session, helper, window) = try await Self.running(launcher)
        guard case .hello(let hello) = try #require(helper.messages.first) else {
            Issue.record("the first message is not hello")
            return
        }
        #expect(hello.geometry.width == 480)
        #expect(hello.geometry.height == 320)
        #expect(session.view.contextID == 77)
        #expect(session.view.statusState == "running")
        #expect(session.tabTitle == "Stand In")
        window.close()
    }

    @Test func contextZeroKeepsThePaneStarting() async throws {
        let launcher = StandInLauncher()
        let session = RemoteLayerPaneSession(source: Self.source, launcher: launcher)
        let window = Self.host(session)
        try await Self.until { launcher.helpers.count == 1 }
        let helper = try #require(launcher.helpers.first)
        helper.send(.context(.init(id: 0)))
        helper.send(.title(.init(text: "after")))
        try await Self.until { session.title == "after" }
        #expect(session.phase == .starting)
        window.close()
    }

    @Test func anotherProtocolVersionEndsTheHelperAsACrash() async throws {
        let launcher = StandInLauncher()
        let session = RemoteLayerPaneSession(source: Self.source, launcher: launcher)
        let window = Self.host(session)
        try await Self.until { launcher.helpers.count == 1 }
        launcher.helpers.first?.send(.ready(.init(version: remoteLayerProtocolVersion + 1, pid: 1, name: "Future")))
        try await Self.until { if case .ended(_, true) = session.phase { true } else { false } }
        #expect(session.view.statusState == "crashed")
        #expect(session.lastError?.contains("protocol") == true)
        window.close()
    }

    @Test func aBrokenLineEndsTheHelperAsACrash() async throws {
        let launcher = StandInLauncher()
        let (session, helper, window) = try await Self.running(launcher)
        helper.write("this is not a message\n")
        try await Self.until { if case .ended(_, true) = session.phase { true } else { false } }
        #expect(session.view.contextID == 0)
        window.close()
    }

    @Test func aHelperThatStopsAnsweringIsNotRespondingThenRecovers() async throws {
        let clock = ManualClock()
        let launcher = StandInLauncher()
        let (session, helper, window) = try await Self.running(launcher, clock: clock)
        // The ping after hello is unanswered: its deadline passes.
        try await clock.waitForSleeper()
        clock.advance(by: RemoteLayerPaneSession.hangTimeout)
        try await Self.until { session.phase == .notResponding }
        #expect(session.view.statusState == "not_responding")
        #expect(session.view.contextID == 77)  // the last picture stays, dimmed
        let seq = try #require(helper.messages.compactMap(\.inputSequence).max())
        helper.send(.ack(.init(seq: seq)))
        try await Self.until { session.phase == .running }
        window.close()
    }

    /// A 2 x 1 PNG, base64: what a helper answers a snapshot request with.
    static let tinyPNG: String = {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 1, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        return rep?.representation(using: .png, properties: [:])?.base64EncodedString() ?? ""
    }()

    @Test func aScreenshotGetsTheHelpersPicture() async throws {
        let launcher = StandInLauncher()
        let (session, helper, window) = try await Self.running(launcher)
        async let picture = session.picture()
        try await Self.until { helper.messages.contains { $0.type == "snapshot" } }
        guard case .snapshot(let request)? = helper.messages.last(where: { $0.type == "snapshot" }) else {
            Issue.record("no snapshot request")
            return
        }
        // Not input: a snapshot request arms no hang check.
        #expect(RemoteLayerMessage.snapshot(request).inputSequence == nil)
        helper.send(.picture(.init(id: request.id, png: Self.tinyPNG, scale: 1)))
        let image = await picture
        #expect(image?.width == 2)
        #expect(image?.height == 1)
        window.close()
    }

    @Test func aHelperThatGivesNoPictureLeavesTheScreenshotWithout() async throws {
        let clock = ManualClock()
        let launcher = StandInLauncher()
        let (session, helper, window) = try await Self.running(launcher, clock: clock)
        let seq = try #require(helper.messages.compactMap(\.inputSequence).max())
        helper.send(.ack(.init(seq: seq)))
        try await Self.until { session.phase == .running }
        async let picture = session.picture(timeout: .seconds(2))
        try await Self.until { helper.messages.contains { $0.type == "snapshot" } }
        try await clock.waitForSleeper()
        clock.advance(by: .seconds(2))
        #expect(await picture == nil)
        #expect(session.phase == .running)  // an unanswered snapshot is no hang
        window.close()
    }

    @Test func lateUnknownAndBrokenPicturesAreNoPicture() async throws {
        let clock = ManualClock()
        let launcher = StandInLauncher()
        let (session, helper, window) = try await Self.running(launcher, clock: clock)
        let seq = try #require(helper.messages.compactMap(\.inputSequence).max())
        helper.send(.ack(.init(seq: seq)))
        try await Self.until { session.phase == .running }
        func lastRequest() -> UInt64? {
            guard case .snapshot(let request)? = helper.messages.last(where: { $0.type == "snapshot" }) else { return nil }
            return request.id
        }
        // A broken PNG: no picture.
        async let broken = session.picture()
        try await Self.until { lastRequest() != nil }
        helper.send(.picture(.init(id: try #require(lastRequest()), png: "not base64 png", scale: 1)))
        #expect(await broken == nil)
        session.sendGeometry(try #require(session.view.hello()).geometry, sizeChanged: true, fenceSource: nil)  // a resize: the next one asks again
        // An answer for an id nobody asked: ignored; the asked one times out; its late answer changes nothing.
        async let timedOut = session.picture(timeout: .seconds(2))
        try await Self.until { (lastRequest() ?? 0) >= 2 }
        let asked = try #require(lastRequest())
        helper.send(.picture(.init(id: asked + 100, png: Self.tinyPNG, scale: 1)))
        try await clock.waitForSleeper()
        clock.advance(by: .seconds(2))
        #expect(await timedOut == nil)
        helper.send(.picture(.init(id: asked, png: Self.tinyPNG, scale: 1)))
        helper.send(.title(.init(text: "after")))
        try await Self.until { session.title == "after" }
        #expect(session.phase == .running)
        window.close()
    }

    @Test func screenshotsInQuickSuccessionShareOnePicture() async throws {
        let launcher = StandInLauncher()
        let (session, helper, window) = try await Self.running(launcher)
        func requests() -> [UInt64] {
            helper.messages.compactMap { if case .snapshot(let request) = $0 { request.id } else { nil } }
        }
        // Two screenshots at once share one request.
        async let first = session.picture()
        async let second = session.picture()
        try await Self.until { !requests().isEmpty }
        await Task.yield()
        helper.send(.picture(.init(id: try #require(requests().last), png: Self.tinyPNG, scale: 1)))
        #expect(await first != nil)
        #expect(await second != nil)
        #expect(requests().count == 1)
        // A window recording asks several times a second: within the reuse window the helper is not asked again.
        #expect(await session.picture() != nil)
        #expect(requests().count == 1)
        // After a resize the old picture no longer fits: the helper is asked.
        session.sendGeometry(try #require(session.view.hello()).geometry, sizeChanged: true, fenceSource: nil)
        async let third = session.picture()
        try await Self.until { requests().count == 2 }
        helper.send(.picture(.init(id: try #require(requests().last), png: Self.tinyPNG, scale: 1)))
        #expect(await third != nil)
        window.close()
    }

    @Test func stripesLeaveADialogsCardUncovered() {
        let pane = NSRect(x: 0, y: 0, width: 100, height: 100)
        let card = NSRect(x: 40, y: 40, width: 20, height: 20)
        let pieces = RemoteLayerPaneView.rects(pane, minus: [card, NSRect(x: 500, y: 500, width: 10, height: 10)])
        #expect(pieces.allSatisfy { $0.intersection(card).isEmpty })
        let area: CGFloat = pieces.reduce(0) { $0 + $1.width * $1.height }
        #expect(area == 9_600)
        #expect(RemoteLayerPaneView.rects(pane, minus: [pane]).isEmpty)
        let untouched: [NSRect] = RemoteLayerPaneView.rects(pane, minus: [])
        #expect(untouched == [pane])
    }

    @Test func closingThePaneEndsAWaitingScreenshot() async throws {
        let launcher = StandInLauncher()
        let (session, helper, window) = try await Self.running(launcher)
        async let picture = session.picture(timeout: .seconds(60))
        try await Self.until { helper.messages.contains { $0.type == "snapshot" } }
        session.close()
        #expect(await picture == nil)
        window.close()
    }

    @Test func aPictureNeverComesFromAGoneHelper() async throws {
        let launcher = StandInLauncher()
        let (session, helper, window) = try await Self.running(launcher)
        async let picture = session.picture(timeout: .seconds(60))
        try await Self.until { helper.messages.contains { $0.type == "snapshot" } }
        helper.close()
        #expect(await picture == nil)
        let empty = RemoteLayerPaneSession(source: nil, launcher: StandInLauncher())
        #expect(await empty.picture() == nil)
        window.close()
    }

    @Test func aPaneOffScreenCountsTheHelpersFramesWithoutCommitting() async throws {
        let launcher = StandInLauncher()
        let (session, helper, window) = try await Self.running(launcher)
        let nudge = session.view.frameNudge
        #expect(session.view.pictureOpacity == 1)
        let stepsBefore = nudge.steps
        // Its tab is not selected: nobody sees the pane, so its frames commit nothing of cmux's
        // (RemoteLayerFrameNudgeTests steps a shown pane's; RemoteLayerPaneSightTests covers the window itself).
        session.view.isHidden = true
        for _ in 0..<3 { helper.send(.frame) }
        try await Self.until { nudge.framesSeen == 3 }
        #expect(nudge.steps == stepsBefore)
        #expect(nudge.unseen == 3)
        #expect(session.view.pictureOpacity == 1)
        #expect(session.report["frames_seen"] as? Int == 3)
        #expect(session.report["frames_unseen"] as? Int == 3)
        #expect(session.phase == .running)
        window.close()
    }

    @Test func anAnsweredPingIsNoHang() async throws {
        let clock = ManualClock()
        let launcher = StandInLauncher()
        let (session, helper, window) = try await Self.running(launcher, clock: clock)
        let seq = try #require(helper.messages.compactMap(\.inputSequence).max())
        helper.send(.ack(.init(seq: seq)))
        helper.send(.title(.init(text: "acked")))
        try await Self.until { session.title == "acked" }
        clock.advance(by: RemoteLayerPaneSession.hangTimeout * 2)
        try await Task.sleep(for: .milliseconds(50)) // test: a cancelled deadline must not fire
        #expect(session.phase == .running)
        window.close()
    }

    @Test(arguments: [
        (RemoteLayerHelperExit.signaled(SIGSEGV), true, "crashed"),
        (RemoteLayerHelperExit.exited(3), true, "crashed"),
        (RemoteLayerHelperExit.exited(0), false, "ended"),
    ])
    func anExitShowsItsState(exit: RemoteLayerHelperExit, crashed: Bool, shown: String) async throws {
        let launcher = StandInLauncher(pid: 999_999)
        let (session, _, window) = try await Self.running(launcher)
        launcher.exit(exit)
        try await Self.until { if case .ended = session.phase { true } else { false } }
        guard case .ended(_, let wasCrash) = session.phase else { return }
        #expect(wasCrash == crashed)
        #expect(session.view.statusState == shown)
        #expect(session.view.contextID == 0)
        #expect(session.exits == [exit.description])
        window.close()
    }

    /// A crashed helper is reaped, and cmux closes its socket then; that close is reported on a later turn, after the
    /// pid is 0. It once read as an attached helper's clean disconnect and replaced the crash with the "quit" card.
    @Test func aCrashReapedBeforeItsSocketClosesStaysACrash() async throws {
        let launcher = StandInLauncher(pid: 999_999)
        let (session, helper, window) = try await Self.running(launcher)
        launcher.exit(.signaled(SIGABRT))
        try await Self.until { if case .ended = session.phase { true } else { false } }
        helper.close()  // the helper's end goes as well
        try await Task.sleep(for: .milliseconds(200)) // test: proves no late close rewrites the end
        #expect(session.phase == .ended(reason: RemoteLayerHelperExit.signaled(SIGABRT).description, crashed: true))
        #expect(session.view.statusState == "crashed")
        #expect(session.exits == [RemoteLayerHelperExit.signaled(SIGABRT).description])
        window.close()
    }

    @Test func anAttachedHelperThatClosesItsSocketQuit() async throws {
        let launcher = StandInLauncher()
        let (session, helper, window) = try await Self.running(launcher)
        helper.close()
        try await Self.until { if case .ended = session.phase { true } else { false } }
        #expect(session.phase == .ended(reason: RemoteLayerHelperExit.disconnected.description, crashed: false))
        #expect(session.exits == [RemoteLayerHelperExit.disconnected.description])
        window.close()
    }

    @Test func aReportedErrorDoesNotMakeACleanQuitACrash() async throws {
        let launcher = StandInLauncher(pid: 999_999)
        let (session, helper, window) = try await Self.running(launcher)
        helper.send(.error(.init(message: "a file was missing", fatal: false)))
        try await Self.until { session.lastError == "a file was missing" }
        launcher.exit(.exited(0))
        try await Self.until { if case .ended = session.phase { true } else { false } }
        #expect(session.phase == .ended(reason: RemoteLayerHelperExit.exited(0).description, crashed: false))
        window.close()
    }

    @Test func forceQuitOfAnAttachedHelperIsACrash() async throws {
        let launcher = StandInLauncher()
        let (session, _, window) = try await Self.running(launcher)
        #expect(session.forceQuit() == 0)
        try await Self.until { if case .ended = session.phase { true } else { false } }
        #expect(session.phase == .ended(reason: RemoteLayerStrings.forcedToQuit, crashed: true))
        window.close()
    }

    @Test func aHelperThatCannotStartIsACrashAndCanBeReopened() async throws {
        let launcher = StandInLauncher()
        launcher.refuseStarts()
        let session = RemoteLayerPaneSession(source: Self.source, launcher: launcher)
        try await Self.until { if case .ended(_, true) = session.phase { true } else { false } }
        #expect(session.starts == 1)
        session.start()
        #expect(session.starts == 2)
    }

    @Test func closingThePaneTellsTheHelperToQuit() async throws {
        let launcher = StandInLauncher()
        let (session, helper, window) = try await Self.running(launcher)
        session.close()
        try await Self.until { helper.messages.contains { $0.type == "quit" } }
        try await Self.until { helper.closeReason == .endOfStream }
        #expect(session.phase == .paused)
        window.close()
    }

    /// The daemon refuses a tab's route with a control character (`conversation_tabs_store.rs`), and the tab was then the
    /// app's alone: a helper opened with arguments had no id and no link.
    @Test func aRouteWithArgumentsIsOneTheDaemonKeeps() {
        for arguments in [["--glass"], ["", "a b", "50%&more", "tab\there", "line\nbreak", "é日本"]] {
            let source = RemoteLayerHelperSource.launch(path: "/Applications/A & B.app", arguments: arguments)
            #expect(source.route.rangeOfCharacter(from: .controlCharacters) == nil, "\(source.route)")
            #expect(RemoteLayerHelperSource(route: source.route) == source)
        }
    }

    @Test func routesRoundTrip() {
        let sources: [RemoteLayerHelperSource] = [Self.source, .launch(path: "/usr/local/bin/tool", arguments: []),
                                                  .attach(socket: "/tmp/helper.sock")]
        for source in sources { #expect(RemoteLayerHelperSource(route: source.route) == source) }
        #expect(RemoteLayerHelperSource(route: "launch:") == nil)
        #expect(RemoteLayerHelperSource(route: "launch-args:&--glass") == nil)
        #expect(RemoteLayerHelperSource(route: "launch-args:%ZZ&/bin/sh") == nil, "a path that does not decode is never the next part")
        #expect(RemoteLayerHelperSource(route: "exec:/bin/sh") == nil)
        #expect(Self.source.displayName == "Stand In")
        #expect(RemoteLayerHelperSource.attach(socket: "/tmp/helper.sock").displayName == "helper.sock")
    }

    @Test func openParametersNameTheHelper() throws {
        let bundle = URL(filePath: "/Applications/cmux DEV.app", directoryHint: .isDirectory)
        #expect(try RemoteLayerPanes.source(["path": "/bin/tool", "args": ["-v"]], appBundle: bundle)
            == .launch(path: "/bin/tool", arguments: ["-v"]))
        #expect(try RemoteLayerPanes.source(["socket": "/tmp/s"], appBundle: bundle) == .attach(socket: "/tmp/s"))
        #expect(try RemoteLayerPanes.source(["empty": true], appBundle: bundle) == nil)
        let sample = try RemoteLayerPanes.source(["sample": true], appBundle: bundle)
        #expect(sample?.route.hasSuffix("Contents/Library/RemoteLayerSample/cmux-remote-layer-sample") == true)
        #expect(throws: RemoteLayerPanes.OpenError.self) { try RemoteLayerPanes.source([:], appBundle: bundle) }
    }
}
