import AppKit
@testable import CmuxNextSidebar
import Testing

@MainActor
@Suite struct PresenceDotsAndHoverRevealFastPathTests {
    @Test func presenceDotsCachesLayoutKeyAndSkipsRedundantConfigure() throws {
        let view = PresenceDotsView(frame: NSRect(x: 0, y: 0, width: 100, height: 24))
        // First configure([]) hides the view even though initial presence is empty.
        view.configure([])
        #expect(view.isHidden)
        #expect(view.preferredWidth == 0)

        let agents = [
            SidebarPresence(id: "a1", name: "Agent 1", activity: .thinking),
            SidebarPresence(id: "a2", name: "Agent 2", activity: .editing),
            SidebarPresence(id: "a3", name: "Agent 3", activity: .running),
            SidebarPresence(id: "a4", name: "Agent 4", activity: .reading),
        ]
        view.configure(agents)
        #expect(!view.isHidden)
        let width1 = view.preferredWidth
        #expect(width1 > 0)

        view.layoutSubtreeIfNeeded()
        let key1 = try #require(view.appliedLayoutKey)
        #expect(key1.shownCount == PresenceDotsView.maxDots)
        #expect(key1.overflowText == "+1")

        // Repeated identical configure does not invalidate layout or change preferredWidth.
        view.configure(agents)
        #expect(view.preferredWidth == width1)
        view.layoutSubtreeIfNeeded()
        #expect(view.appliedLayoutKey == key1)
    }

    @Test func clearMarksMeetingIconsClearsOnlyOverlappingMarks() {
        let row = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 28))
        let kept = NSView(frame: NSRect(x: 160, y: 4, width: 20, height: 20))
        let overlappingMark = NSView(frame: NSRect(x: 162, y: 4, width: 16, height: 20))
        let separateMark = NSView(frame: NSRect(x: 100, y: 4, width: 16, height: 20))
        row.addSubview(kept)
        row.addSubview(overlappingMark)
        row.addSubview(separateMark)

        let cleared = row.clearMarksMeetingIcons(keep: [nil, kept], marks: [nil, overlappingMark, separateMark], fades: false)
        #expect(cleared.count == 1)
        #expect(cleared.first === overlappingMark)
        #expect(overlappingMark.alphaValue == 0)
        #expect(separateMark.alphaValue == 1)
    }
}
