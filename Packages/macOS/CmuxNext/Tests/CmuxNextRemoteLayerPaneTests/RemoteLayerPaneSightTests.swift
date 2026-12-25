import AppKit
import CmuxNextCompat
@testable import CmuxNextRemoteLayerPane
import CmuxNextTestSupport
import CmuxRemoteLayerWire
import QuartzCore
import Testing

/// What a helper is told about being seen. A hidden helper shows nothing, so macOS's word that its window is covered
/// needs a window that covers it: on one Mac windows in plain sight had no `.visible` for up to 78 seconds after a
/// launch, and every first pane stayed blank that long (2026-12-23).
///
/// The test process gets no reports from the window server, so each test sets its window's state, posts the report
/// AppKit would post and says whether other windows hide it.
@MainActor @Suite(.serialized, .closesItsWindows)
struct RemoteLayerPaneSightTests {
    typealias Stand = RemoteLayerPaneSessionTests

    /// A window whose occlusion state and Space the test sets, on screen unless the test says it is not shown yet.
    final class ReportedWindow: NSWindow {
        var reported: NSWindow.OcclusionState = []
        var activeSpace = true
        var onScreen = true
        override var occlusionState: NSWindow.OcclusionState { reported }
        override var isVisible: Bool { onScreen }
        override var isOnActiveSpace: Bool { activeSpace }
    }

    /// The report the window server sends AppKit when `window` is covered or uncovered.
    static func report(_ state: NSWindow.OcclusionState, for window: ReportedWindow) {
        window.reported = state
        // AppKit posts this on the default center, where FrameScheduler's one occlusion observer listens; the object is
        // a window only this test made and holds, so observers act on that window alone.
        // global-notice-allow: the object is this test's own window (see above)
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
    }

    struct Pane {
        let session: RemoteLayerPaneSession
        let helper: Stand.StandInHelper
        let runtime: RemoteLayerHelperRuntime
        let window: ReportedWindow

        /// Every state the helper was told, in order.
        @MainActor var told: [RemoteLayerMessage.SurfaceState] {
            helper.messages.compactMap { if case .surfaceState(let state) = $0 { state } else { nil } }
        }
    }

    /// Whether other windows hide the test's window, and how often that was asked.
    final class Others {
        var hide: Bool
        var asked = 0
        init(hide: Bool) { self.hide = hide }
    }

    /// A pane of a shared helper, in a window macOS has not called visible; a tab of `panes`, if given.
    static func opened(in panes: RemoteLayerPanes? = nil, behind others: Others = Others(hide: false),
                       onScreen: Bool = true) async throws -> Pane {
        _ = NSApplication.shared // the sight rule asks whether the app is active
        let launcher = Stand.StandInLauncher()
        let runtime = RemoteLayerHelperRuntime(source: Stand.source, launcher: launcher)
        let session: RemoteLayerPaneSession
        if let panes {
            let key = await panes.identity(Stand.source)
            panes.runtimes[key] = runtime
            panes.prepare("pane", source: Stand.source)
            session = panes.session(for: "pane")
        } else {
            session = RemoteLayerPaneSession(source: Stand.source, launcher: launcher, runtime: runtime)
        }
        session.isBehindOthers = { _ in
            others.asked += 1
            return others.hide
        }
        let frame = NSRect(x: 0, y: 0, width: 480, height: 320)
        let window = ReportedWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false // ARC owns it; `close()` must not release it again
        window.onScreen = onScreen
        session.view.frame = frame
        window.contentView?.addSubview(session.view)
        try await Stand.until { !launcher.helpers.isEmpty }
        let helper = try #require(launcher.helpers.first)
        helper.send(.ready(.init(pid: 0, name: "Stand In")))
        let pane = Pane(session: session, helper: helper, runtime: runtime, window: window)
        try await Stand.until { !pane.told.isEmpty }
        return pane
    }

    @Test func aWindowInPlainSightShowsItsHelperWhateverMacOSSays() async throws {
        let pane = try await Self.opened()
        defer { pane.window.closeAfterTest() }
        defer { pane.runtime.stop() }
        #expect(!pane.window.occlusionState.contains(.visible))
        #expect(pane.told.first?.state != .hidden)
        #expect(!pane.session.surfaceHidden)
        // Its frames reach the screen too: a helper told it shows, whose frames cmux drops, would stand still.
        #expect(RemoteLayerFrameNudge.isShown(pane.session.view))
        // macOS reports it covered, as when another app took the keyboard: nothing covers it.
        Self.report([], for: pane.window)
        #expect(!pane.session.surfaceHidden)
        // The same after macOS had once called it visible.
        Self.report([.visible], for: pane.window)
        Self.report([], for: pane.window)
        #expect(!pane.session.surfaceHidden)
        #expect(RemoteLayerFrameNudge.isShown(pane.session.view))
    }

    /// A window not shown yet is about to appear: its helper is told it shows, and the helper's frames commit in cmux's
    /// window. A helper that draws once before the window appears and then sits still sends no other frame, so skipping
    /// that one would leave showing it to chance.
    @Test func aWindowNotShownYetTakesItsHelpersFrames() async throws {
        let pane = try await Self.opened(onScreen: false)
        defer { pane.window.closeAfterTest() }
        defer { pane.runtime.stop() }
        #expect(!pane.window.isVisible && !pane.window.occlusionState.contains(.visible))
        #expect(pane.told.first?.state != .hidden)
        let surface = try #require(pane.session.surfaceID)
        pane.helper.send(.surface(id: surface, message: .resized(.init(width: 480, height: 320))))
        pane.helper.send(.surface(id: surface, message: .context(.init(id: 77))))
        try await Stand.until { pane.session.view.contextID == 77 }
        let nudge = pane.session.view.frameNudge
        let seen = nudge.framesSeen, steps = nudge.steps
        pane.helper.send(.surface(id: surface, message: .frame))
        try await Stand.until { nudge.framesSeen == seen + 1 }
        #expect(nudge.steps > steps)
        #expect(nudge.unseen == 0)
    }

    @Test func aWindowCoveredFromTheStartHidesItsHelperUntilItShows() async throws {
        let others = Others(hide: true)
        let pane = try await Self.opened(behind: others)
        defer { pane.window.closeAfterTest() }
        defer { pane.runtime.stop() }
        #expect(pane.told.first?.state == .hidden)
        #expect(pane.told.first?.reason == .occluded)
        others.hide = false
        Self.report([.visible], for: pane.window)
        #expect(!pane.session.surfaceHidden)
    }

    @Test func aCoveredWindowHidesItsHelperUntilItShowsAgain() async throws {
        let others = Others(hide: false)
        let pane = try await Self.opened(behind: others)
        defer { pane.window.closeAfterTest() }
        defer { pane.runtime.stop() }
        Self.report([.visible], for: pane.window)
        #expect(!pane.session.surfaceHidden)
        others.hide = true
        Self.report([], for: pane.window)
        #expect(pane.session.surfaceHidden)
        #expect(!RemoteLayerFrameNudge.isShown(pane.session.view))
        try await Stand.until { pane.told.last?.state == .hidden }
        #expect(pane.told.last?.reason == .occluded)
        others.hide = false
        Self.report([.visible], for: pane.window)
        #expect(!pane.session.surfaceHidden)
        #expect(RemoteLayerFrameNudge.isShown(pane.session.view))
        try await Stand.until { pane.told.last?.state != .hidden }
    }

    /// Asking the window server is a round trip, so a helper's frames never do.
    @Test func framesNeverAskWhatIsInFront() async throws {
        let others = Others(hide: false)
        let pane = try await Self.opened(behind: others)
        defer { pane.window.closeAfterTest() }
        defer { pane.runtime.stop() }
        let asked = others.asked
        for _ in 0..<50 { _ = RemoteLayerFrameNudge.isShown(pane.session.view) }
        #expect(others.asked == asked)
        Self.report([.visible], for: pane.window)
        #expect(others.asked == asked, "macOS calls it visible: nothing to check")
    }

    @Test func anotherSpaceHidesItsHelper() async throws {
        let pane = try await Self.opened()
        defer { pane.window.closeAfterTest() }
        defer { pane.runtime.stop() }
        pane.window.activeSpace = false
        Self.report([], for: pane.window)
        #expect(pane.session.surfaceHidden)
        #expect(!RemoteLayerFrameNudge.isShown(pane.session.view))
    }

    @Test func aDisplayAsleepHidesTheHelperAndWakingShowsItWithNoReport() async throws {
        let panes = RemoteLayerPanes()
        let workspace = NotificationCenter()
        panes.lifecycle.start(panes, presence: AppPresence(app: NotificationCenter(), workspace: workspace))
        let pane = try await Self.opened(in: panes)
        defer { pane.window.closeAfterTest() }
        defer { pane.runtime.stop() }
        #expect(!pane.session.surfaceHidden)
        workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        #expect(pane.session.surfaceHidden)
        workspace.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        #expect(!pane.session.surfaceHidden)
    }
}
