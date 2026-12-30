import AppKit
@testable import CmuxNextTabs
import Testing

@MainActor
struct AgentPresenceTagViewFastPathTests {
    @Test func cachesLayoutAndLayerStateAcrossRepeatPasses() {
        let view = AgentPresenceTagView(frame: .zero)
        let presence = TabPresence(summary: "Codex", colorKey: "codex", drive: nil)
        view.configure(presence)
        #expect(!view.isHidden)

        let container = NSRect(x: 0, y: 0, width: 600, height: 400)
        view.place(in: container, top: 0)
        let placedFrame = view.frame
        view.layoutSubtreeIfNeeded()
        let firstLayout = view.appliedLayoutKey
        #expect(firstLayout != nil)

        view.place(in: container, top: 0)
        #expect(view.frame == placedFrame)
        view.layout()
        #expect(view.appliedLayoutKey == firstLayout)

        view.updateLayer()
        let firstLayer = view.appliedLayerKey
        #expect(firstLayer != nil)
        view.updateLayer()
        #expect(view.appliedLayerKey == firstLayer)

        view.configure(nil)
        #expect(view.isHidden)
        #expect(view.appliedLayoutKey == nil)
    }
}
