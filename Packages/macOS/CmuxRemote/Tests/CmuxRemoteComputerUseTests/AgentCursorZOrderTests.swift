// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation
import Testing
@testable import CmuxRemoteComputerUse

@Suite struct AgentCursorZOrderTests {
    private static func win(_ id: CGWindowID, pid: pid_t, layer: Int = 0, _ rect: CGRect) -> AgentCursorZOrder.WindowInfo {
        AgentCursorZOrder.WindowInfo(id: id, pid: pid, layer: layer, frame: rect, alpha: 1.0)
    }

    @Test func cursorHidesUnderForegroundAppsAndDrawsOnSameLayerWhenVisible() {
        let own = Self.win(30, pid: 999, CGRect(x: 0, y: 0, width: 1440, height: 900))
        let app2 = Self.win(11, pid: 101, CGRect(x: 750, y: 50, width: 200, height: 500))
        let cmux = Self.win(10, pid: 100, CGRect(x: 0, y: 0, width: 800, height: 600))
        let target = Self.win(20, pid: 200, CGRect(x: 100, y: 100, width: 900, height: 400))
        let stack = [own, app2, cmux, target]

        // Covered by cmux (first foreground app): hidden.
        #expect(AgentCursorZOrder.placement(at: CGPoint(x: 300, y: 200), windowID: 20, in: stack, ownPID: 999) == .hidden)
        // Covered by second software app stacked on top: hidden.
        #expect(AgentCursorZOrder.placement(at: CGPoint(x: 850, y: 200), windowID: 20, in: stack, ownPID: 999) == .hidden)
        // Peeking out beside both apps: placed directly above target on target's exact layer (0).
        #expect(AgentCursorZOrder.placement(at: CGPoint(x: 970, y: 200), windowID: 20, in: stack, ownPID: 999)
            == .aboveWindow(id: 20, layer: 0))
        // Target window minimized / hidden / another Space: hidden.
        #expect(AgentCursorZOrder.placement(at: CGPoint(x: 300, y: 200), windowID: 99, in: stack, ownPID: 999) == .hidden)
        // Screen-coordinate action (no windowID): resolves to frontmost window under tip instead of floating.
        #expect(AgentCursorZOrder.placement(at: CGPoint(x: 850, y: 200), windowID: nil, in: stack, ownPID: 999)
            == .aboveWindow(id: 11, layer: 0))
        // Explicit Show Cursor spotlight: floats on top.
        #expect(AgentCursorZOrder.placement(at: CGPoint(x: 300, y: 200), windowID: 20, in: stack, ownPID: 999, spotlight: true)
            == .alwaysOnTop)
    }

    @Test func cursorEventParsesWindowIDFromStringAndNumber() throws {
        let fromString = try #require(AgentCursorEvent(json: Data(#"{"kind":"click","session":"s1","at":{"x":10,"y":20},"window_id":"42"}"#.utf8)))
        #expect(fromString.windowID == 42)
        let fromNumber = try #require(AgentCursorEvent(json: Data(#"{"kind":"move","session":"s1","at":{"x":10,"y":20},"window_id":77}"#.utf8)))
        #expect(fromNumber.windowID == 77)
    }
}
