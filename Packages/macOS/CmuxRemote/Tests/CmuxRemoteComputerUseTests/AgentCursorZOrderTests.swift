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
        let own = Self.win(30, pid: 999, layer: 100, CGRect(x: 0, y: 0, width: 1440, height: 900))
        let app2 = Self.win(11, pid: 101, layer: 8, CGRect(x: 750, y: 50, width: 200, height: 500))
        let cmux = Self.win(10, pid: 100, layer: 3, CGRect(x: 0, y: 0, width: 800, height: 600))
        let lowerLayer = Self.win(12, pid: 102, layer: 0, CGRect(x: 900, y: 50, width: 200, height: 500))
        let target = Self.win(20, pid: 200, layer: 3, CGRect(x: 100, y: 100, width: 900, height: 400))
        let stack = [own, app2, cmux, lowerLayer, target]

        // Covered by cmux (same layer 3, in front): hidden.
        #expect(AgentCursorZOrder.placement(at: CGPoint(x: 300, y: 200), windowID: 20, in: stack, ownPID: 999) == .hidden)
        // Covered by second software app at a higher layer (layer 8): hidden.
        #expect(AgentCursorZOrder.placement(at: CGPoint(x: 850, y: 200), windowID: 20, in: stack, ownPID: 999) == .hidden)
        // Peeking out beside foreground apps (lowerLayer is layer 0 < target layer 3, so it does not occlude):
        // placed directly above target forwarding target's exact nonzero layer (3).
        #expect(AgentCursorZOrder.placement(at: CGPoint(x: 970, y: 200), windowID: 20, in: stack, ownPID: 999)
            == .aboveWindow(id: 20, layer: 3))
        // Target window minimized / hidden / another Space: hidden.
        #expect(AgentCursorZOrder.placement(at: CGPoint(x: 300, y: 200), windowID: 99, in: stack, ownPID: 999) == .hidden)
        // Screen-coordinate action (no windowID): resolves to frontmost window under tip with its layer (8).
        #expect(AgentCursorZOrder.placement(at: CGPoint(x: 850, y: 200), windowID: nil, in: stack, ownPID: 999)
            == .aboveWindow(id: 11, layer: 8))
        // Explicit Show Cursor spotlight: floats on top.
        #expect(AgentCursorZOrder.placement(at: CGPoint(x: 300, y: 200), windowID: 20, in: stack, ownPID: 999, spotlight: true)
            == .alwaysOnTop)
    }

    @Test func cursorEventParsesWindowIDFromStringAndNumberAndRejectsZero() throws {
        let fromString = try #require(AgentCursorEvent(json: Data(#"{"kind":"click","session":"s1","at":{"x":10,"y":20},"window_id":"42"}"#.utf8)))
        #expect(fromString.windowID == 42)
        let fromNumber = try #require(AgentCursorEvent(json: Data(#"{"kind":"move","session":"s1","at":{"x":10,"y":20},"window_id":77}"#.utf8)))
        #expect(fromNumber.windowID == 77)
        let zeroString = try #require(AgentCursorEvent(json: Data(#"{"kind":"move","session":"s1","at":{"x":10,"y":20},"window_id":"0"}"#.utf8)))
        #expect(zeroString.windowID == nil)
        let zeroNumber = try #require(AgentCursorEvent(json: Data(#"{"kind":"move","session":"s1","at":{"x":10,"y":20},"window_id":0}"#.utf8)))
        #expect(zeroNumber.windowID == nil)
    }

    @Test @MainActor func trackerClearsStaleTargetOnTargetlessEventAndRestoresAfterSpotlight() throws {
        let tracker = AgentCursorZOrder.Tracker()
        let targeted = try #require(AgentCursorEvent(json: Data(#"{"kind":"click","session":"s1","at":{"x":10,"y":20},"window_id":"42"}"#.utf8)))
        tracker.note(targeted)
        #expect(tracker.targetWindowID == 42)

        // Terminal refusal keeps prior target so the ended caption stays on its window's layer.
        let refusal = try #require(AgentCursorEvent(json: Data(#"{"kind":"refused","session":"s1","reason":"Stopped","ends":true}"#.utf8)))
        tracker.note(refusal)
        #expect(tracker.targetWindowID == 42)

        // Non-terminal targetless event clears the cached target so coordinate fallback can run.
        let targetless = try #require(AgentCursorEvent(json: Data(#"{"kind":"click","session":"s1","at":{"x":50,"y":60}}"#.utf8)))
        tracker.note(targetless)
        #expect(tracker.targetWindowID == nil)

        // Spotlight enables spotlightMode, and expiry restores normal pinned tracking.
        tracker.noteSpotlight(desktopTip: CGPoint(x: 50, y: 60), duration: 4)
        #expect(tracker.spotlightMode)
        tracker.endSpotlight()
        #expect(!tracker.spotlightMode)
        tracker.stop()
    }

    @Test func macOSDockAndNotificationCenterFullScreenChromeNeverOccludeAppWindows() {
        // Real macOS CGWindowListCopyWindowInfo always lists full-screen transparent Dock (layer 20),
        // Notification Center (layer 23), and Window Server (layer 24+) ahead of every layer-0 app.
        let status = Self.win(2346, pid: 186, layer: 2_147_483_630, CGRect(x: 1896, y: 1, width: 28, height: 28))
        let menubar = Self.win(5, pid: 186, layer: 24, CGRect(x: 0, y: 0, width: 1920, height: 30))
        let notifCenter = Self.win(3304, pid: 39067, layer: 23, CGRect(x: 0, y: 0, width: 1920, height: 1080))
        let dockMain = Self.win(14, pid: 860, layer: 20, CGRect(x: 0, y: 0, width: 1920, height: 1080))
        let dockSecond = Self.win(15, pid: 860, layer: 20, CGRect(x: 1920, y: 0, width: 1440, height: 900))
        let cmux = Self.win(3279, pid: 47118, layer: 0, CGRect(x: 410, y: 91, width: 1100, height: 720))
        let calc = Self.win(62, pid: 850, layer: 0, CGRect(x: 510, y: 400, width: 230, height: 408))
        let calcDisplay2 = Self.win(63, pid: 850, layer: 0, CGRect(x: 2000, y: 200, width: 230, height: 408))

        // Background: Calculator is behind cmux at (600, 500) -> hidden.
        let bgStack = [status, menubar, notifCenter, dockMain, dockSecond, cmux, calc, calcDisplay2]
        #expect(AgentCursorZOrder.placement(at: CGPoint(x: 600, y: 500), windowID: 62, in: bgStack, ownPID: 999) == .hidden)

        // Foreground: user clicks Calculator to bring it in front of cmux -> must draw above Calculator,
        // NOT hide behind Dock (layer 20) or Notification Center (layer 23).
        let fgStack = [status, menubar, notifCenter, dockMain, dockSecond, calc, cmux, calcDisplay2]
        #expect(AgentCursorZOrder.placement(at: CGPoint(x: 600, y: 500), windowID: 62, in: fgStack, ownPID: 999)
            == .aboveWindow(id: 62, layer: 0))

        // Secondary display: Calculator on display 2 under secondary Dock (layer 20) -> visible.
        #expect(AgentCursorZOrder.placement(at: CGPoint(x: 2100, y: 350), windowID: 63, in: fgStack, ownPID: 999)
            == .aboveWindow(id: 63, layer: 0))

        // Coordinate-only fallback resolves to Calculator (layer 0), never Notification Center (layer 23).
        #expect(AgentCursorZOrder.windowAt(CGPoint(x: 600, y: 500), in: fgStack, ownPID: 999) == 62)
        #expect(AgentCursorZOrder.placement(at: CGPoint(x: 600, y: 500), windowID: nil, in: fgStack, ownPID: 999)
            == .aboveWindow(id: 62, layer: 0))
    }
}
