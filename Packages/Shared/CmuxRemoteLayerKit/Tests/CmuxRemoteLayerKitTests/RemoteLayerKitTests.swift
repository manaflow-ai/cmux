import AppKit
import CmuxRemoteLayerWire
import Testing
@testable import CmuxRemoteLayerKit

// Headless: nothing here makes a window, an NSApplication or a CAContext.

@Suite("Cursor names")
struct RemoteLayerCursorNameTests {
    @Test("raw values are the wire names cmux maps, and stay stable")
    func rawValues() {
        #expect(RemoteLayerCursorName.allCases.map(\.rawValue) == [
            "arrow", "iBeam", "pointingHand", "openHand", "closedHand", "crosshair", "resizeLeftRight", "resizeUpDown",
            "operationNotAllowed", "dragCopy", "dragLink", "contextualMenu", "iBeamVertical", "disappearingItem", "custom",
        ])
    }

    @Test("a cursor message round-trips by name")
    func cursorMessage() throws {
        for name in RemoteLayerCursorName.allCases {
            var framing = RemoteLayerFraming()
            let message = RemoteLayerMessage.cursor(.init(name: name.rawValue))
            let decoded = try framing.feed(RemoteLayerFraming.encode(message))
            #expect(decoded == [message])
        }
    }

    @Test("system cursors are sent by name, not as images")
    @MainActor
    func systemCursorsByName() {
        let pairs: [(NSCursor, RemoteLayerCursorName)] = [
            (.arrow, .arrow), (.iBeam, .iBeam), (.pointingHand, .pointingHand), (.crosshair, .crosshair),
            (.resizeLeftRight, .resizeLeftRight), (.iBeamCursorForVerticalLayout, .iBeamVertical),
        ]
        for (cursor, name) in pairs {
            let message = RemoteLayerCursorCapture.message(for: cursor)
            #expect(message == .init(name: name.rawValue))
        }
    }
}

@Suite("Scroll phase mapping")
struct RemoteLayerScrollPhaseTests {
    @Test("NSEvent phases map to CGScrollPhase values")
    @MainActor
    func scrollPhase() {
        #expect(RemoteLayerInput.cgScrollPhase([]) == 0)
        #expect(RemoteLayerInput.cgScrollPhase(.began) == 1)
        #expect(RemoteLayerInput.cgScrollPhase(.changed) == 2)
        #expect(RemoteLayerInput.cgScrollPhase(.stationary) == 2)
        #expect(RemoteLayerInput.cgScrollPhase(.ended) == 4)
        #expect(RemoteLayerInput.cgScrollPhase(.cancelled) == 8)
        #expect(RemoteLayerInput.cgScrollPhase(.mayBegin) == 128)
    }

    @Test("NSEvent momentum phases map to CGMomentumScrollPhase values")
    @MainActor
    func momentumPhase() {
        #expect(RemoteLayerInput.cgMomentumPhase([]) == 0)
        #expect(RemoteLayerInput.cgMomentumPhase(.began) == 1)
        #expect(RemoteLayerInput.cgMomentumPhase(.changed) == 2)
        #expect(RemoteLayerInput.cgMomentumPhase(.stationary) == 2)
        #expect(RemoteLayerInput.cgMomentumPhase(.ended) == 3)
        #expect(RemoteLayerInput.cgMomentumPhase(.cancelled) == 3)
    }
}

/// AppKit's private live-resize methods ``RemoteLayerWindow/setLiveResize(_:)`` calls. A misspelled selector would not
/// trap (the window asks `responds(to:)` first) but would quietly drop live resize, so each is checked against AppKit.
@Suite("Live resize methods")
struct RemoteLayerLiveResizeMethodsTests {
    @Test("each is spelled as AppKit's and NSWindow has it")
    func liveResizeMethods() {
        let methods: [(Selector, String)] = [
            (#selector(RemoteLayerLiveResizeMethods.startLiveResize), "_startLiveResize"),
            (#selector(RemoteLayerLiveResizeMethods.endLiveResize), "_endLiveResize"),
        ]
        for (selector, name) in methods {
            #expect(NSStringFromSelector(selector) == name)
            #expect(NSWindow.instancesRespond(to: selector), "NSWindow has no \(name)")
        }
    }
}
