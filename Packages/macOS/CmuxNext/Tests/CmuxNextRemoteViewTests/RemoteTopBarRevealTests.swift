import AppKit
@testable import CmuxNextRemoteView
import Foundation
import Testing

#if DEBUG

/// Open Desktop's top bar comes back the way Screen Sharing's does (Rust's `viewerLook.topBar`, the default `best`):
/// a handle while it is faded, More › Keep Toolbar Shown, the bar back on ⌃⌥⎋, and Stop set apart.
/// Leo 2026-11-29: "idk how to get the top bar to appear when i want it".
@MainActor
@Suite struct RemoteTopBarRevealTests {
    private func livePane() -> RemoteDesktopPane {
        let source = MockRemoteStreamSource(status: RemoteViewStatus(state: .streaming))
        let pane = RemoteDesktopPane(hostName: "vm", source: source, inputSink: nil, initialMode: .view, viaCloudTunnel: true,
                                     modeControl: .takeOver)
        pane.view.frame = CGRect(x: 0, y: 0, width: 900, height: 500)
        pane.apply(.status(RemoteViewStatus(state: .streaming)))
        pane.apply(.frameShown)
        pane.view.layoutSubtreeIfNeeded()
        return pane
    }

    @Test func theDefaultRevealIsEveryWayBack() {
        let rules = RemoteTopBarRules.of("")
        #expect(rules == RemoteTopBarRules.of("best"))
        #expect(rules.autoHide && rules.handle && rules.pin && rules.releaseReveals && rules.leaveApart)
        #expect(!RemoteTopBarRules.of("fade").handle, "the bar as it was has no handle")
    }

    @Test func aFadedBarLeavesAHandleThatBringsItBack() throws {
        let pane = livePane()
        let view = pane.view
        #expect(view.toolbar.hitTest(CGPoint(x: view.toolbar.frame.midX, y: view.toolbar.frame.midY)) == nil, "faded")
        #expect(!view.handle.isHidden, "a faded bar over a live picture says it is there")
        #expect(view.handle.frame.midX == view.bounds.midX.rounded(), "at the top center")

        view.handle.onReveal()
        #expect(view.toolbar.isRevealed, "the handle brings the bar back without the pointer over the pane")
        #expect(view.handle.isHidden, "the handle goes while the bar shows")
    }

    @Test func keepToolbarShownKeepsItUp() {
        let pane = livePane()
        let toolbar = pane.view.toolbar
        #expect(toolbar.showsMore, "More holds Keep Toolbar Shown")
        #expect(!toolbar.isRevealed)
        toolbar.pressKeepShown()
        #expect(pane.view.keepsToolbarShown)
        #expect(toolbar.isRevealed, "kept shown over a live picture")
        #expect(pane.view.handle.isHidden)
        toolbar.pressKeepShown()
        #expect(!toolbar.isRevealed, "turned off, it fades again")
    }

    @Test func releasingTheKeyboardBringsTheBarBack() {
        let pane = livePane()
        #expect(!pane.view.toolbar.isRevealed)
        pane.view.capture.controller.onReleaseKeyboard?()
        #expect(pane.view.toolbar.isRevealed, "⌃⌥⎋ hands the keyboard back and the bar comes back")
    }

    @Test func stopSitsApart() throws {
        let pane = livePane()
        let gap = try #require(pane.view.toolbar.stopGap)
        #expect(gap == RemoteHoverToolbar.stopApartSpacing, "a click meant for More never ends the session")
    }

    @Test func noHandleBeforeThereIsAPicture() {
        let source = MockRemoteStreamSource(status: RemoteViewStatus(state: .connecting))
        let pane = RemoteDesktopPane(hostName: "vm", source: source, inputSink: nil)
        pane.apply(.status(RemoteViewStatus(state: .connecting)))
        #expect(pane.view.handle.isHidden, "the bar stays up over the connecting card; no handle")
    }
}
#endif
