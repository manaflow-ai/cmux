import AppKit
import CmuxNextTestSupport
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// A row picked in the host's popup panel (WebPopupHost: a menu with no room in the pane, such as the composer's
/// Cloud options > Machine size) is the person's click, but it lands in the panel, not the pane's web view. Its
/// replayed click opens `cmux://settings/machines/cloud.defaultMachineSize` (Change default size…), which
/// AgentPaneNavigation.openOutside opens only by spending a gesture: without one the click did nothing.
@MainActor
struct AgentPanePopupPickGestureTests {
    private func event(sourcePID: Int64) throws -> NSEvent {
        let click = try #require(CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp,
                                          mouseCursorPosition: .zero, mouseButton: .left)?.withoutHeldKeys())
        click.setIntegerValueField(.eventSourceUnixProcessID, value: sourcePID)
        return try #require(NSEvent(cgEvent: click))
    }

    @Test func aPersonsPickInThePopupPanelOpensItsSettingsLink() throws {
        let gestures = AgentPaneUserGestures()
        #expect(!gestures.isAvailable)
        AgentPaneView.recordPick(gestures, sources: EventSourceProcesses(), event: try event(sourcePID: 0))
        var opened: [URL] = []
        let link = try #require(URL(string: "cmux://settings/machines/cloud.defaultMachineSize"))
        #expect(AgentPaneNavigation.openOutside(link, gestures: gestures, open: { _ in }, openApp: { opened.append($0); return true }))
        #expect(opened == [link])
    }

    @Test func aPostedPickOrOneOutsideAnEventGrantsNothing() throws {
        let gestures = AgentPaneUserGestures()
        AgentPaneView.recordPick(gestures, sources: EventSourceProcesses(), event: try event(sourcePID: Int64(getpid()) + 1))
        #expect(!gestures.isAvailable, "another process's posted click must not open a link")
        AgentPaneView.recordPick(gestures, sources: EventSourceProcesses(), event: nil)
        #expect(!gestures.isAvailable, "a pick outside event dispatch must not open a link")
    }
}
