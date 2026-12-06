import AppKit
import Testing
@testable import CmuxNextAgentPane

/// A chat pane that came back into sight while its probe said nothing (a Space switch whose occlusion came before
/// `isOnActiveSpace` turned true, a window brought back without an occlusion change) kept the frames it held while
/// hidden, and its socket kept leaving its chat's stream out, so the page showed the chat as it was when it went
/// away until a click sent a request whose reply took the held frames along. The pacer looks at the pane's sight
/// again whenever frames come, and the probe looks once more a while after each occlusion change.
@Suite(.serialized)
@MainActor
struct AgentPaneMissedSightTests {
    typealias Rig = AgentPaneHiddenPacingTests.Rig

    @Test func aPaneShownWithoutItsProbeSayingSoTakesItsHeldFramesWithTheNextOne() {
        let rig = Rig(hidden: true)
        rig.arrive()
        rig.arrive()
        #expect(rig.calls == 0)
        #expect(rig.pacer.held)
        // In sight again, and no probe report.
        rig.hidden = false
        rig.arrive()
        #expect(rig.calls == 1, "a shown pane kept its frames held until something its page waits on came")
        #expect(!rig.pacer.held)
    }

    @Test func framesComingToAPaneShownWithoutItsProbeSayingSoTellItsSightAgain() {
        let rig = Rig(hidden: true)
        var told: [Bool] = []
        rig.pacer.onSightChange = { told.append($0.hidden) }
        rig.pacer.reportSight()
        #expect(told == [true])
        rig.hidden = false
        rig.arrive()
        // The socket stops leaving the chat's stream out and tells the page to read what it missed.
        #expect(told == [true, false])
        rig.arrive()
        #expect(told == [true, false], "a frame with no change of sight told it again")
    }

    @Test func theProbeLooksAgainLateAfterItsWindowsOcclusionChanges() async throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200), styleMask: [.titled],
                              backing: .buffered, defer: true)
        defer { window.close() }
        let probe = AgentPaneVisibilityProbe(frame: .zero)
        var looks = 0
        probe.onChange = { looks += 1 }
        window.contentView?.addSubview(probe)
        looks = 0
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        #expect(looks >= 1, "the probe did not look when its window's occlusion changed")
        // Its looks right then (and after that pass's commit) are done.
        try await Task.sleep(for: .milliseconds(150))
        let early = looks
        // A Space switch posts occlusion before `isOnActiveSpace` turns true: it looks once more later.
        try await Task.sleep(for: .milliseconds(1_500))
        #expect(looks > early, "no late look after an occlusion change")
        // Out of its window: it hears nothing.
        probe.removeFromSuperview()
        let gone = looks
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        try await Task.sleep(for: .milliseconds(800))
        #expect(looks == gone)
    }
}
