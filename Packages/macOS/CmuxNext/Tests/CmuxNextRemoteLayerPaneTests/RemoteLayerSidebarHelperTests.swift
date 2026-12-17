import AppKit
import CmuxNextControl
@testable import CmuxNextRemoteLayerPane
import CmuxNextSettings
import CmuxNextWakeupsTestSupport
import CmuxRemoteLayerWire
import Observation
import Testing

/// A helper app as the left sidebar (PROTOCOL.md, "A helper as the left sidebar"), against a stand-in helper: the
/// person's choice starts one helper per window, which draws only once it has a picture; a helper that is not added,
/// is still starting, stops answering, crashes or quits does not draw, so cmux's own sidebar shows, and cmux's notice
/// offers the fix and the way back; clearing the choice ends the helper.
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
        let launcher = Sessions.StandInLauncher()
        let clock = ManualClock()
        let setting = Setting()
        let card = Card()
        var helpers: RemoteLayerSidebarHelpers { panes.sidebar }

        init(panes: RemoteLayerPanes = RemoteLayerPanes(), standIn: Bool = true) {
            self.panes = panes
            if standIn {
                panes.makeSession = { [launcher, clock] source, restored, once in
                    RemoteLayerPaneSession(source: source, restored: restored, launcher: launcher, clock: clock, once: once)
                }
            }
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

        /// The host's view where the sidebar keeps it: in a window, hidden until the helper draws.
        func mount(_ host: RemoteLayerSidebarHost) throws -> NSWindow {
            let view = try #require(host.view)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 500), styleMask: [.borderless], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false // ARC owns it; `close()` must not release it again
            view.frame = NSRect(x: 0, y: 0, width: 240, height: 500)
            view.isHidden = true
            window.contentView?.addSubview(view)
            return window
        }

        /// A window's host whose stand-in helper runs and has sent a picture.
        func drawing(window id: String = "w1") async throws -> (RemoteLayerSidebarHost, Sessions.StandInHelper, NSWindow) {
            let started = launcher.helpers.count
            let host = helpers.host(window: id)
            setting.value = RemoteLayerSidebarHelpers.setting(for: RemoteLayerSidebarHelperTests.app)
            try await Sessions.until { host.session != nil }
            let window = try mount(host)
            try await Sessions.until { launcher.helpers.count == started + 1 }
            let helper = try #require(launcher.helpers.last)
            try await Sessions.until { helper.messages.contains { $0.type == "hello" } }
            helper.send(.ready(.init(pid: 42, name: "Stand In")))
            helper.send(.context(.init(id: 77)))
            try await Sessions.until { host.isDrawn }
            return (host, helper, window)
        }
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
        try await Sessions.until { rig.launcher.helpers.count == 1 }
        #expect(host.session?.phase == .starting)
        #expect(!host.isDrawn)
        #expect(rig.card.shown.isEmpty)
        window.close()
    }

    @Test func aChosenHelperDrawsOnceItHasAPictureAndKnowsItsWindow() async throws {
        let rig = Rig()
        let (host, helper, window) = try await rig.drawing()
        #expect(host.key == "sidebar:w1")
        #expect(host.session?.source == .launch(path: Self.app, arguments: ["--cmux-sidebar", "--cmux-window", "w1"]))
        #expect(host.session?.view.sitsInSidebar == true)
        // It said hello from the hidden view the sidebar keeps in the region: the helper drew for the region's size.
        guard case .hello(let hello)? = helper.messages.first else {
            Issue.record("the first message is not hello")
            return
        }
        #expect(hello.geometry.width == 240)
        #expect(hello.geometry.height == 500)
        #expect(rig.panes.sessions["sidebar:w1"] === host.session)
        #expect(rig.card.shown.isEmpty)
        window.close()
    }

    @Test func aPictureOfNothingDoesNotDraw() async throws {
        let rig = Rig()
        let (host, helper, window) = try await rig.drawing()
        helper.send(.context(.init(id: 0)))
        try await Sessions.until { !host.isDrawn }
        #expect(host.session?.phase == .running)
        window.close()
    }

    @Test func aCrashFallsBackAndTheNoticeOffersReopenAndTheBuiltInSidebar() async throws {
        let rig = Rig()
        let (host, helper, window) = try await rig.drawing()
        var changes = 0
        host.onChange = { changes += 1 }
        helper.write("this is not a message\n")
        try await Sessions.until { !host.isDrawn }
        try await Sessions.until { rig.card.shown.count == 1 }
        #expect(changes > 0)
        let notice = try #require(rig.card.shown.first)
        #expect(notice.id.hasPrefix("sidebar-helper.crashed:"))
        #expect(notice.actions.map(\.id) == [RemoteLayerSidebarNotice.reopen, RemoteLayerSidebarNotice.builtIn])
        #expect(notice.actions.map(\.prominent) == [true, false])
        // Reopen starts it again, and its notice goes.
        await rig.helpers.answered(RemoteLayerSidebarNotice.reopen)
        try await Sessions.until { rig.launcher.helpers.count == 2 }
        #expect(host.session?.phase == .starting)
        try await Sessions.until { rig.card.withdrawn == 1 }
        window.close()
    }

    @Test func aHelperThatStopsAnsweringFallsBackThenDrawsAgain() async throws {
        let rig = Rig()
        let (host, helper, window) = try await rig.drawing()
        try await rig.clock.waitForSleeper()
        rig.clock.advance(by: RemoteLayerPaneSession.hangTimeout)
        try await Sessions.until { host.session?.phase == .notResponding }
        #expect(!host.isDrawn)
        try await Sessions.until { rig.card.shown.count == 1 }
        #expect(rig.card.shown.first?.actions.map(\.id) == [RemoteLayerSidebarNotice.forceQuit, RemoteLayerSidebarNotice.builtIn])
        let seq = try #require(helper.messages.compactMap(\.inputSequence).max())
        helper.send(.ack(.init(seq: seq)))
        try await Sessions.until { host.isDrawn }
        try await Sessions.until { rig.card.withdrawn == 1 }
        window.close()
    }

    @Test func aHelperThatQuitsFallsBack() async throws {
        let rig = Rig()
        let (host, helper, window) = try await rig.drawing()
        helper.close()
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

    @Test func eachWindowGetsItsOwnHelperProcess() async throws {
        let rig = Rig()
        let (one, _, first) = try await rig.drawing(window: "w1")
        let (two, _, second) = try await rig.drawing(window: "w2")
        #expect(rig.launcher.helpers.count == 2)
        #expect(one.session !== two.session)
        #expect(rig.helpers.host(window: "w1") === one)
        #expect(two.session?.source == .launch(path: Self.app, arguments: ["--cmux-sidebar", "--cmux-window", "w2"]))
        let state = rig.helpers.state()
        #expect(state["sidebar"] as? String == Self.app)
        let windows = try #require(state["windows"] as? [String: Any])
        #expect(Set(windows.keys) == ["w1", "w2"])
        #expect((windows["w2"] as? [String: Any])?["tab"] as? String == "sidebar:w2")
        #expect((windows["w2"] as? [String: Any])?["drawn"] as? Bool == true)
        // A window that closes ends its own helper; the other keeps drawing.
        one.release()
        #expect(one.session == nil)
        #expect(rig.panes.sessions.keys.sorted() == ["sidebar:w2"])
        #expect(two.isDrawn)
        first.close()
        second.close()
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
