import AppKit
import CmuxNextControl
@testable import CmuxNextRemoteLayerPane
import CmuxNextSettings
import CmuxNextWakeupsTestSupport
import CmuxRemoteLayerWire
import Observation
import Testing

/// A helper app as the left sidebar (PROTOCOL.md, "A helper as the left sidebar"), against a stand-in helper: the
/// person's choice starts one process with a surface per window, which draws only once it has a picture; a helper that
/// is not added, is missing, is still starting, runs a build the person has not said to use, stops answering, crashes
/// or quits does not draw, so cmux's own sidebar shows, and cmux's notice offers the fix and the way back; clearing the
/// choice ends the helper.
@MainActor @Suite(.serialized)
struct RemoteLayerSidebarHelperTests {
    typealias Sessions = RemoteLayerPaneSessionTests
    static let app = "/Applications/Stand In.app"

    /// `sidebar.workspaceListApp`, as the settings would hold it.
    @Observable final class Setting {
        var value: String?
        var written: [String?] = []
    }

    /// The sidebar's notice card: what cmux asked, how often a notice was taken away, and the person's answers.
    final class Card {
        var shown: [RemoteLayerSidebarNotice] = []
        var withdrawn = 0
        var answers: [String] = []
    }

    struct Rig {
        let panes: RemoteLayerPanes
        let launcher: Sessions.StandInLauncher
        let clock = ManualClock()
        let setting = Setting()
        let card = Card()
        var helpers: RemoteLayerSidebarHelpers { panes.sidebar }

        init(panes: RemoteLayerPanes = RemoteLayerPanes(), standIn: Bool = true, launcher: Sessions.StandInLauncher = .init()) {
            self.panes = panes
            self.launcher = launcher
            if standIn { panes.standIn = (launcher, clock) }
            panes.sidebar.chosen = { [setting] in setting.value }
            panes.sidebar.write = { [setting] value, _ in
                setting.written.append(value)
                setting.value = value
            }
            panes.sidebar.ask = { [card] notice in
                card.shown.append(notice)
                if !card.answers.isEmpty { return card.answers.removeFirst() }
                while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) } // test: waits to be taken away
                card.withdrawn += 1
                return nil
            }
        }

        /// The host's view where the sidebar keeps it: in a region of a window, shown only while the helper draws, as
        /// `SidebarRegionSwap` does on each change.
        func mount(_ host: RemoteLayerSidebarHost) throws -> Bar {
            let view = try #require(host.view)
            let bar = Bar()
            host.onChange = { [weak host, weak bar] in
                bar?.changes += 1
                host?.view?.isHidden = host?.isDrawn != true
            }
            view.frame = bar.region.bounds
            view.isHidden = true
            bar.region.addSubview(view)
            return bar
        }

        /// The surface of `host` as the helper got it.
        func opened(_ host: RemoteLayerSidebarHost, by helper: Sessions.StandInHelper) -> RemoteLayerMessage.SurfaceOpen? {
            helper.messages.lazy.compactMap { if case .surfaceOpen(let open) = $0, open.id == host.session?.surfaceID { open } else { nil } }.first
        }

        /// The messages the helper got for `host`'s surface.
        func received(_ host: RemoteLayerSidebarHost, by helper: Sessions.StandInHelper) -> [RemoteLayerMessage] {
            helper.messages.compactMap { if case .surface(let id, let message) = $0, id == host.session?.surfaceID { message } else { nil } }
        }

        /// The helper draws `host`'s surface at the size it was given, as the SDK does.
        func draw(_ host: RemoteLayerSidebarHost, by helper: Sessions.StandInHelper, context: UInt32 = 77) async throws {
            try await Sessions.until { opened(host, by: helper) != nil }
            let open = try #require(opened(host, by: helper))
            helper.send(.surface(id: open.id, message: .resized(.init(width: open.geometry.width, height: open.geometry.height))))
            helper.send(.surface(id: open.id, message: .context(.init(id: context))))
        }

        /// A window's host whose stand-in helper runs and has sent a picture. The first one starts the process.
        func drawing(window id: String = "w1") async throws -> (RemoteLayerSidebarHost, Sessions.StandInHelper, Bar) {
            let host = helpers.host(window: id)
            setting.value = RemoteLayerSidebarHelpers.setting(for: RemoteLayerSidebarHelperTests.app)
            try await Sessions.until { host.session != nil }
            let bar = try mount(host)
            try await Sessions.until { !launcher.helpers.isEmpty }
            let helper = try #require(launcher.helpers.last)
            try await greet(helper)
            try await draw(host, by: helper)
            try await Sessions.until { host.isDrawn }
            return (host, helper, bar)
        }

        /// The helper answers cmux's hello, once.
        func greet(_ helper: Sessions.StandInHelper) async throws {
            try await Sessions.until { helper.messages.contains { $0.type == "hello" } }
            guard !helper.messages.contains(where: { $0.type == "surface.open" }) else { return }
            helper.send(.ready(.init(version: 2, pid: 42, name: "Stand In")))
        }
    }

    /// A window's sidebar: the region the helper's view sits in, inside a container collapsing the sidebar hides.
    final class Bar {
        /// The tests' windows are never on screen; a helper is told it is hidden while its window is covered.
        final class Seen: NSWindow {
            override var occlusionState: NSWindow.OcclusionState { .visible }
        }

        let window = Seen(contentRect: NSRect(x: 0, y: 0, width: 240, height: 500), styleMask: [.borderless], backing: .buffered, defer: true)
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 500))
        let region = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 500))
        var changes = 0

        init() {
            window.isReleasedWhenClosed = false // ARC owns it; `close()` must not release it again
            container.addSubview(region)
            window.contentView?.addSubview(container)
        }

        func close() { window.close() }
    }

    @Test func theSettingNamesAHelperOnlyAsHelperPath() {
        typealias Helpers = RemoteLayerSidebarHelpers
        #expect(Helpers.path(from: nil) == nil)
        // An extension's id draws the workspace list alone (`cmux.sidebar/1`): not a helper.
        #expect(Helpers.path(from: "local/workspace-list") == nil)
        #expect(Helpers.path(from: "helper:") == nil)
        #expect(Helpers.path(from: "helper:   ") == nil)
        #expect(Helpers.path(from: "helper:/Applications/Rows.app") == "/Applications/Rows.app")
        #expect(Helpers.path(from: "helper:~/Rows.app") == ("~/Rows.app" as NSString).expandingTildeInPath)
        #expect(Helpers.path(from: Helpers.setting(for: "/a b/Rows.app")) == "/a b/Rows.app")
    }

    @Test func withNoHelperChosenNothingIsMadeOrStarted() async throws {
        let rig = Rig()
        let host = rig.helpers.host(window: "w1")
        rig.setting.value = "local/workspace-list"
        try await Task.sleep(for: .milliseconds(50)) // test: proves nothing starts by itself
        #expect(host.session == nil)
        #expect(host.view == nil)
        #expect(!host.isDrawn)
        #expect(rig.panes.sessions.isEmpty)
        #expect(rig.launcher.helpers.isEmpty)
        #expect(rig.card.shown.isEmpty)
    }

    @Test func makingAWindowsHostNeverWaitsOnTheHelper() async throws {
        let rig = Rig()
        rig.setting.value = RemoteLayerSidebarHelpers.setting(for: Self.app)
        // The turn that makes the window's sidebar: no session, no view, nothing drawn, though a helper is chosen.
        let host = rig.helpers.host(window: "w1")
        #expect(host.session == nil)
        #expect(host.view == nil)
        #expect(!host.isDrawn)
        #expect(rig.launcher.helpers.isEmpty)
        // Later it starts, and until its first picture cmux's own sidebar stays.
        try await Sessions.until { host.session != nil }
        let window = try rig.mount(host)
        defer { window.close() }
        try await Sessions.until { rig.launcher.helpers.count == 1 }
        #expect(host.session?.phase == .starting)
        #expect(!host.isDrawn)
        #expect(rig.card.shown.isEmpty)
    }

    @Test func aChosenHelperDrawsOnceItHasAPictureAndKnowsItsWindow() async throws {
        let rig = Rig()
        let (host, helper, window) = try await rig.drawing()
        #expect(host.key == "sidebar:w1")
        #expect(host.session?.source == .launch(path: Self.app, arguments: ["--cmux-sidebar", "--cmux-window", "w1"]))
        #expect(host.session?.view.sitsInSidebar == true)
        // Opened from the hidden view the sidebar keeps in the region, and not told it is hidden: the helper draws for the
        // region's size while cmux's own sidebar still shows.
        let open = try #require(rig.opened(host, by: helper))
        #expect(open.args == ["--cmux-sidebar", "--cmux-window", "w1"])
        #expect(open.geometry.width == 240)
        #expect(open.geometry.height == 500)
        #expect(!host.surfaceStates(helper).contains(.hidden))
        #expect(rig.panes.sessions["sidebar:w1"] === host.session)
        #expect(rig.card.shown.isEmpty)
        window.close()
    }

    @Test func aPictureOfNothingDoesNotDraw() async throws {
        let rig = Rig()
        let (host, helper, window) = try await rig.drawing()
        helper.send(.surface(id: try #require(host.session?.surfaceID), message: .context(.init(id: 0))))
        try await Sessions.until { !host.isDrawn }
        #expect(host.session?.phase == .running)
        window.close()
    }

    @Test func aCrashFallsBackAndTheNoticeOffersReopenAndTheBuiltInSidebar() async throws {
        let rig = Rig()
        let (host, _, window) = try await rig.drawing()
        window.changes = 0
        rig.launcher.exit(.signaled(11))
        try await Sessions.until { !host.isDrawn }
        #expect(host.session?.phase == .ended(reason: RemoteLayerHelperExit.signaled(11).description, crashed: true))
        try await Sessions.until { rig.card.shown.count == 1 }
        #expect(window.changes > 0)
        #expect(host.view?.isHidden == true)
        let notice = try #require(rig.card.shown.first)
        #expect(notice.id.hasPrefix("sidebar-helper.crashed:"))
        #expect(notice.actions.map(\.id) == [RemoteLayerSidebarNotice.reopen, RemoteLayerSidebarNotice.builtIn])
        #expect(notice.actions.map(\.prominent) == [true, false])
        // Reopen starts it again, and its notice goes.
        await rig.helpers.answered(RemoteLayerSidebarNotice.reopen)
        try await Sessions.until { rig.launcher.helpers.count == 2 }
        try await Sessions.until { rig.card.withdrawn == 1 }
        // It says hello and draws again, in the same place.
        let again = try #require(rig.launcher.helpers.last)
        try await rig.greet(again)
        try await rig.draw(host, by: again)
        try await Sessions.until { host.isDrawn && host.view?.isHidden == false }
        window.close()
    }

    @Test func aHelperThatStopsAnsweringFallsBackThenDrawsAgain() async throws {
        let rig = Rig()
        let (host, helper, window) = try await rig.drawing()
        // The ping after its surface opened is unanswered; the process's own timers sleep on the clock too.
        try await Sessions.until { rig.clock.sleeperDeadlines.contains { $0.offset == RemoteLayerPaneSession.hangTimeout } }
        rig.clock.advance(by: RemoteLayerPaneSession.hangTimeout)
        try await Sessions.until { host.session?.phase == .notResponding }
        #expect(!host.isDrawn)
        try await Sessions.until { rig.card.shown.count == 1 }
        #expect(rig.card.shown.first?.actions.map(\.id) == [RemoteLayerSidebarNotice.forceQuit, RemoteLayerSidebarNotice.builtIn])
        let seq = try #require(rig.received(host, by: helper).compactMap(\.inputSequence).max())
        helper.send(.surface(id: try #require(host.session?.surfaceID), message: .ack(.init(seq: seq))))
        try await Sessions.until { host.isDrawn }
        try await Sessions.until { rig.card.withdrawn == 1 }
        window.close()
    }

    @Test func aHelperThatQuitsFallsBack() async throws {
        let rig = Rig()
        let (host, _, window) = try await rig.drawing()
        rig.launcher.exit(.exited(0))
        try await Sessions.until { if case .ended(_, false)? = host.session?.phase { true } else { false } }
        #expect(!host.isDrawn)
        try await Sessions.until { rig.card.shown.count == 1 }
        #expect(rig.card.shown.first?.id.hasPrefix("sidebar-helper.quit:") == true)
        window.close()
    }

    @Test func aHelperThePersonHasNotAddedIsNeverStarted() async throws {
        // The real launcher over an empty list: signed code the person has not added.
        let rig = Rig(panes: RemoteLayerPanes(approvals: RemoteLayerHelperApprovals(storage: .memory())), standIn: false)
        var asked = 0
        rig.panes.prompt.present = { if $0 != nil { asked += 1 } }
        let host = rig.helpers.host(window: "w1")
        rig.setting.value = RemoteLayerSidebarHelpers.setting(for: RemoteLayerHelperApprovalTests.signed)
        try await Sessions.until { if case .blocked(.notAdded)? = host.session?.phase { true } else { false } }
        #expect(!host.isDrawn)
        #expect(host.session?.pid == 0)
        #expect(rig.panes.helpers.current.isEmpty)
        // No approval card by itself: only the sidebar's notice, which offers Add and the way back.
        try await Sessions.until { rig.card.shown.count == 1 }
        try await Task.sleep(for: .milliseconds(100)) // test: proves no approval card follows by itself
        #expect(asked == 0)
        #expect(rig.card.shown.first?.id == "sidebar-helper.blocked:not_added")
        #expect(rig.card.shown.first?.actions.map(\.id) == [RemoteLayerSidebarNotice.add, RemoteLayerSidebarNotice.builtIn])
    }

    @Test func theNoticesBuiltInSidebarClearsTheChoiceAndEndsTheHelper() async throws {
        let rig = Rig()
        let (host, helper, window) = try await rig.drawing()
        await rig.helpers.answered(RemoteLayerSidebarNotice.builtIn)
        #expect(rig.setting.written == [nil])
        try await Sessions.until { host.session == nil }
        #expect(host.view == nil)
        #expect(!host.isDrawn)
        #expect(rig.panes.sessions.isEmpty)
        try await Sessions.until { helper.messages.contains { $0.type == "quit" } }
        window.close()
    }

    @Test func anotherHelperTakesTheFirstOnesPlace() async throws {
        let rig = Rig()
        let (host, helper, window) = try await rig.drawing()
        let first = host.session
        rig.setting.value = RemoteLayerSidebarHelpers.setting(for: "/Applications/Other.app")
        try await Sessions.until { host.session != nil && host.session !== first }
        try await Sessions.until { helper.messages.contains { $0.type == "quit" } }
        #expect(!host.isDrawn)
        #expect(host.session?.source == .launch(path: "/Applications/Other.app", arguments: ["--cmux-sidebar", "--cmux-window", "w1"]))
        window.close()
    }

    @Test func everyWindowsSidebarIsASurfaceOfOneProcess() async throws {
        let rig = Rig()
        let (one, helper, first) = try await rig.drawing(window: "w1")
        let (two, same, second) = try await rig.drawing(window: "w2")
        #expect(rig.launcher.helpers.count == 1)
        #expect(helper === same)
        #expect(one.session !== two.session)
        #expect(one.session?.runtime != nil && one.session?.runtime === two.session?.runtime)
        #expect(rig.helpers.host(window: "w1") === one)
        // Each surface says which window it is for.
        #expect(rig.opened(one, by: helper)?.args == ["--cmux-sidebar", "--cmux-window", "w1"])
        #expect(rig.opened(two, by: helper)?.args == ["--cmux-sidebar", "--cmux-window", "w2"])
        let state = rig.helpers.state()
        #expect(state["sidebar"] as? String == Self.app)
        let windows = try #require(state["windows"] as? [String: Any])
        #expect(Set(windows.keys) == ["w1", "w2"])
        #expect((windows["w2"] as? [String: Any])?["tab"] as? String == "sidebar:w2")
        #expect((windows["w2"] as? [String: Any])?["drawn"] as? Bool == true)
        // A window that closes ends its own surface; the process and the other window's keep going.
        let closed = try #require(one.session?.surfaceID)
        one.release()
        #expect(one.session == nil)
        #expect(rig.panes.sessions.keys.sorted() == ["sidebar:w2"])
        try await Sessions.until { helper.messages.contains(.surfaceClose(.init(id: closed))) }
        #expect(two.isDrawn)
        #expect(!helper.messages.contains(.quit))
        // A crash takes the picture from every window at once: each shows cmux's own sidebar.
        let (third, _, bar) = try await rig.drawing(window: "w3")
        rig.launcher.exit(.signaled(11))
        try await Sessions.until { !two.isDrawn && !third.isDrawn }
        // The notice is one, and Reopen brings every window back on one process.
        try await Sessions.until { rig.card.shown.count == 1 }
        await rig.helpers.answered(RemoteLayerSidebarNotice.reopen)
        try await Sessions.until { rig.launcher.helpers.count == 2 }
        let again = try #require(rig.launcher.helpers.last)
        try await rig.greet(again)
        try await rig.draw(two, by: again)
        try await rig.draw(third, by: again, context: 78)
        try await Sessions.until { two.isDrawn && third.isDrawn }
        #expect(rig.launcher.helpers.count == 2)
        first.close()
        second.close()
        bar.close()
    }

    // MARK: Coming back by itself, and the states nobody asked for

    @Test func aHelperCmuxKeepsRunningComesBackByItselfAfterACrash() async throws {
        let rig = Rig()
        let (host, _, window) = try await rig.drawing()
        let runtime = try #require(host.session?.runtime)
        runtime.supervising = true // `CMUXHelperBackground`, or Open at Launch
        rig.launcher.exit(.signaled(11))
        // cmux's own sidebar shows before any restart: the clock is still, so nothing starts the helper again meanwhile.
        try await Sessions.until { host.session?.phase == .starting && host.view?.isHidden == true }
        #expect(!host.isDrawn)
        // A second later cmux starts it again, with no question: the first restart is not worth a card.
        try await Sessions.until { rig.clock.sleeperDeadlines.contains { $0.offset == .seconds(1) } }
        #expect(rig.card.shown.isEmpty)
        rig.clock.advance(by: .seconds(1))
        try await Sessions.until { rig.launcher.helpers.count == 2 }
        let again = try #require(rig.launcher.helpers.last)
        try await rig.greet(again)
        try await rig.draw(host, by: again)
        try await Sessions.until { host.isDrawn && host.view?.isHidden == false }
        #expect(host.restarts == 1)
        // One that keeps crashing says so, and how to be rid of it.
        rig.launcher.exit(.signaled(11))
        try await Sessions.until { rig.card.shown.count == 1 }
        #expect(!host.isDrawn)
        #expect(rig.card.shown.first?.id == "sidebar-helper.restarting")
        #expect(rig.card.shown.first?.actions.map(\.id) == [RemoteLayerSidebarNotice.builtIn])
        await rig.helpers.answered(RemoteLayerSidebarNotice.builtIn)
        try await Sessions.until { host.session == nil }
        window.close()
    }

    @Test func aHelperThatNeverDrawsLeavesCmuxsOwnSidebarAndIsEnded() async throws {
        let rig = Rig()
        let host = rig.helpers.host(window: "w1")
        rig.setting.value = RemoteLayerSidebarHelpers.setting(for: Self.app)
        try await Sessions.until { host.session != nil }
        let window = try rig.mount(host)
        try await Sessions.until { rig.launcher.helpers.count == 1 && rig.clock.sleeperDeadlines.contains { $0.offset == RemoteLayerPaneSession.readyTimeout } }
        #expect(!host.isDrawn)
        rig.clock.advance(by: RemoteLayerPaneSession.readyTimeout)
        try await Sessions.until { if case .ended? = host.session?.phase { true } else { false } }
        #expect(!host.isDrawn)
        try await Sessions.until { rig.card.shown.count == 1 }
        #expect(rig.card.shown.first?.actions.last?.id == RemoteLayerSidebarNotice.builtIn)
        window.close()
    }

    @Test func aHelperThatIsGoneFromTheDiskLeavesCmuxsOwnSidebar() async throws {
        // The real launcher: the app the setting names was deleted, or its disk is not there.
        let rig = Rig(standIn: false)
        let host = rig.helpers.host(window: "w1")
        rig.setting.value = RemoteLayerSidebarHelpers.setting(for: "/Applications/Not There \(UUID().uuidString).app")
        try await Sessions.until { if case .ended? = host.session?.phase { true } else { false } }
        #expect(!host.isDrawn)
        try await Sessions.until { rig.card.shown.count == 1 }
        #expect(rig.card.shown.first?.actions.map(\.id) == [RemoteLayerSidebarNotice.reopen, RemoteLayerSidebarNotice.builtIn])
    }

    @Test func aBuildThePersonHasNotSaidToUseDoesNotTakeTheSidebar() async throws {
        // A new build runs in Preview, which gets no click or key: no way to switch workspaces on it.
        let approvals = RemoteLayerHelperApprovals(storage: .memory())
        let build = try RemoteLayerCode.file(RemoteLayerHelperApprovalTests.signed).get().signer
        let rig = Rig(panes: RemoteLayerPanes(approvals: approvals), launcher: .init(preview: build))
        let host = rig.helpers.host(window: "w1")
        rig.setting.value = RemoteLayerSidebarHelpers.setting(for: Self.app)
        try await Sessions.until { host.session != nil }
        let window = try rig.mount(host)
        try await Sessions.until { rig.launcher.helpers.count == 1 }
        let helper = try #require(rig.launcher.helpers.last)
        try await rig.greet(helper)
        try await rig.draw(host, by: helper)
        try await Sessions.until { host.session?.phase == .running }
        #expect(!host.isDrawn)
        #expect(host.view?.isHidden == true)
        try await Sessions.until { rig.card.shown.count == 1 }
        #expect(rig.card.shown.first?.actions.map(\.id) == [RemoteLayerSidebarNotice.useBuild, RemoteLayerSidebarNotice.builtIn])
        // The notice only asks: cmux's approval card decides. Declined, nothing changes; Show New Build, it draws.
        let card = RemoteLayerControlMethodsTests.Card(rig.panes, answer: .added)
        await rig.helpers.answered(RemoteLayerSidebarNotice.useBuild)
        #expect(card.shown.count == 1)
        try await Sessions.until { host.isDrawn && host.view?.isHidden == false }
        #expect(rig.launcher.helpers.count == 1, "the running build is used; it is not started again")
        try await Sessions.until { rig.card.withdrawn == 1 }
        window.close()
    }

    @Test func aHelperNotFromAnAllowedSourceSaysWhy() {
        let notice = RemoteLayerSidebarHelpers.notice(for: .blocked(.notAllowedSource), name: "Rows")
        #expect(notice?.actions.map(\.id) == [RemoteLayerSidebarNotice.builtIn])
    }

    // MARK: The sidebar's size, look and collapse

    @Test func theHelperFollowsTheSidebarsWidth() async throws {
        let rig = Rig()
        let (host, helper, window) = try await rig.drawing()
        for width in [160.0, 360.0] {
            host.view?.setFrameSize(NSSize(width: width, height: 480))
            try await Sessions.until { rig.received(host, by: helper).contains { if case .geometry(let geometry) = $0 { geometry.width == width && geometry.height == 480 } else { false } } }
        }
        #expect(host.isDrawn)
        window.close()
    }

    @Test func theHelperFollowsLightAndDark() async throws {
        let rig = Rig()
        let (host, helper, window) = try await rig.drawing()
        for (name, dark) in [(NSAppearance.Name.darkAqua, true), (.aqua, false), (.darkAqua, true)] {
            window.window.appearance = NSAppearance(named: name)
            try await Sessions.until {
                rig.received(host, by: helper).compactMap { if case .appearance(let look) = $0 { look.dark } else { nil } }.last == dark
                    || (rig.received(host, by: helper).allSatisfy { $0.type != "appearance" } && rig.opened(host, by: helper)?.appearance.dark == dark)
            }
        }
        #expect(host.isDrawn)
        window.close()
    }

    @Test func aCollapsedSidebarPausesTheHelperAndExpandingShowsItAgain() async throws {
        let rig = Rig()
        let (host, helper, window) = try await rig.drawing()
        window.container.isHidden = true
        try await Sessions.until { host.surfaceStates(helper).last == .hidden }
        // It keeps running, so expanding shows it at once.
        #expect(host.isDrawn)
        window.container.isHidden = false
        try await Sessions.until { host.surfaceStates(helper).last == .visible }
        #expect(host.view?.isHidden == false)
        #expect(rig.launcher.helpers.count == 1)
        #expect(rig.card.shown.isEmpty)
        window.close()
    }

    @Test func aHelperStartedUnderACollapsedSidebarDrawsWhenItExpands() async throws {
        let rig = Rig()
        let host = rig.helpers.host(window: "w1")
        rig.setting.value = RemoteLayerSidebarHelpers.setting(for: Self.app)
        try await Sessions.until { host.session != nil }
        let window = try rig.mount(host)
        window.container.isHidden = true
        try await Sessions.until { rig.launcher.helpers.count == 1 }
        let helper = try #require(rig.launcher.helpers.last)
        try await rig.greet(helper)
        try await Sessions.until { host.surfaceStates(helper).last == .hidden }
        // Hidden, it draws nothing. The helper's own view is hidden too, so only the region says when it shows.
        #expect(!host.isDrawn)
        window.container.isHidden = false
        try await Sessions.until { host.surfaceStates(helper).last == .visible }
        try await rig.draw(host, by: helper)
        try await Sessions.until { host.isDrawn && host.view?.isHidden == false }
        window.close()
    }

    // MARK: remoteLayer.sidebar.set / clear

    private func code(_ body: () async throws -> JSONValue) async -> String? {
        do { _ = try await body() } catch let error as ControlError { return error.code } catch { return "other" }
        return nil
    }

    @Test func settingAnAddedHelperWritesTheChoiceWithNoCard() async throws {
        let approvals = RemoteLayerHelperApprovals(storage: .memory())
        let signed = RemoteLayerHelperApprovalTests.signed
        _ = try await approvals.add(RemoteLayerCode.file(signed).get().signer, name: "sleep")
        let rig = Rig(panes: RemoteLayerPanes(approvals: approvals), standIn: false)
        let card = RemoteLayerControlMethodsTests.Card(rig.panes, answer: nil)
        let bundle = URL(fileURLWithPath: "/Applications/cmux.app")
        // By its path, and by the name it was added under.
        for helper in [signed, "sleep"] {
            let reply = try await RemoteLayerControlMethods.setSidebar(rig.panes, helper: helper, sample: false, appBundle: bundle, asker: nil)
            #expect(reply["sidebar"]?.stringValue == signed)
        }
        #expect(rig.setting.written == ["helper:" + signed, "helper:" + signed])
        #expect(card.shown.isEmpty)
    }

    @Test func settingCodeThePersonHasNotAddedWaitsForTheirAnswer() async throws {
        let rig = Rig(panes: RemoteLayerPanes(approvals: RemoteLayerHelperApprovals(storage: .memory())), standIn: false)
        let bundle = URL(fileURLWithPath: "/Applications/cmux.app")
        let signed = RemoteLayerHelperApprovalTests.signed
        let declining = RemoteLayerControlMethodsTests.Card(rig.panes, answer: .declined)
        #expect(await code { try await RemoteLayerControlMethods.setSidebar(rig.panes, helper: signed, sample: false, appBundle: bundle, asker: nil) } == "declined")
        #expect(declining.shown.count == 1)
        #expect(rig.setting.written.isEmpty)
        // Their Add on the card adds it and makes it the sidebar (another app's panes: a decline is remembered 2 minutes).
        let other = Rig(panes: RemoteLayerPanes(approvals: RemoteLayerHelperApprovals(storage: .memory())), standIn: false)
        let adding = RemoteLayerControlMethodsTests.Card(other.panes, answer: .added)
        #expect(await code { try await RemoteLayerControlMethods.setSidebar(other.panes, helper: signed, sample: false, appBundle: bundle, asker: nil) } == nil)
        #expect(adding.shown.count == 1)
        #expect(other.setting.written == ["helper:" + signed])
    }

    @Test func settingRefusesWhatItCannotShowAndWritesNothing() async throws {
        let rig = Rig(panes: RemoteLayerPanes(approvals: RemoteLayerHelperApprovals(storage: .memory())), standIn: false)
        let card = RemoteLayerControlMethodsTests.Card(rig.panes, answer: .added)
        let bundle = URL(fileURLWithPath: "/Applications/cmux.app")
        let script = try RemoteLayerHelperApprovalTests.scratch("tool", Data("#!/bin/sh\nexit 0\n".utf8))
        #expect(await code { try await RemoteLayerControlMethods.setSidebar(rig.panes, helper: script, sample: false, appBundle: bundle, asker: nil) } == "not_signed")
        #expect(await code { try await RemoteLayerControlMethods.setSidebar(rig.panes, helper: "nothing-added", sample: false, appBundle: bundle, asker: nil) } == "not_found")
        #expect(await code { try await RemoteLayerControlMethods.setSidebar(rig.panes, helper: nil, sample: false, appBundle: bundle, asker: nil) } == "invalid_params")
        #expect(card.shown.isEmpty)
        #expect(rig.setting.written.isEmpty)
    }

    @Test func clearAlwaysAnswersAndLeavesAnExtensionsListAlone() async throws {
        let rig = Rig()
        // Nothing chosen, and an extension's workspace list: nothing to clear, and still an answer.
        for value in [nil, "local/workspace-list"] as [String?] {
            rig.setting.value = value
            #expect(await code { try await RemoteLayerControlMethods.clearSidebar(rig.panes) } == nil)
            #expect(rig.setting.value == value)
        }
        #expect(rig.setting.written.isEmpty)
        let (host, _, window) = try await rig.drawing()
        #expect(await code { try await RemoteLayerControlMethods.clearSidebar(rig.panes) } == nil)
        #expect(rig.setting.written == [nil])
        try await Sessions.until { host.session == nil }
        #expect(rig.helpers.state()["sidebar"] is NSNull)
        window.close()
    }

    @Test func theControlSocketHasTheSidebarMethods() {
        let panes = RemoteLayerPanes()
        let methods = RemoteLayerControlMethods.make(panes, appBundle: URL(fileURLWithPath: "/Applications/cmux.app"), caller: { _ in nil }, open: { _, _ in [:] })
        for name in ["remoteLayer.sidebar.set", "remoteLayer.sidebar.clear", "remoteLayer.sidebar.state"] {
            #expect(methods.contains { $0.name == name })
        }
    }
}

private extension RemoteLayerSidebarHost {
    /// The states of this window's surface `helper` was told, in order.
    func surfaceStates(_ helper: RemoteLayerPaneSessionTests.StandInHelper) -> [RemoteLayerMessage.SurfaceStateValue] {
        helper.messages.compactMap { if case .surfaceState(let state) = $0, state.id == session?.surfaceID { state.state } else { nil } }
    }
}
