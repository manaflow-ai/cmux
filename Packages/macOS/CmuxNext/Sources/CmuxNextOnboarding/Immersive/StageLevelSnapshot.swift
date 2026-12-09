import AppKit

/// The stage's window levels from before it stepped aside (another app took the front, or a hand-off),
/// put back as they were when the person returns: levels and order only, never a frame. A refocus
/// (Leo: "focusing away from that display then clicking back onto it makes it jump") lays nothing out
/// again; only a change of stage or of the stage's display does (`isCurrent`).
@MainActor
struct StageLevelSnapshot {
    /// Back to front: each window and the level it had.
    private(set) var entries: [(window: NSWindow, level: NSWindow.Level)]
    let stage: ImmersiveStage
    let screenFrame: NSRect?

    /// `windows`' visible ones and their levels, back to front by the app's window order
    /// (`ordered`: front to back, `NSApp.orderedWindows` by default).
    init(_ windows: [NSWindow], stage: ImmersiveStage, screenFrame: NSRect?, ordered: [NSWindow] = NSApp.orderedWindows) {
        let rank = { (window: NSWindow) in ordered.firstIndex { $0 === window } ?? Int.max }
        entries = windows.filter(\.isVisible).sorted { rank($0) > rank($1) }.map { ($0, $0.level) }
        self.stage = stage
        self.screenFrame = screenFrame
    }

    /// Whether putting it back is right: the same stage on the same display.
    func isCurrent(stage: ImmersiveStage, screenFrame: NSRect?) -> Bool {
        self.stage == stage && self.screenFrame == screenFrame
    }

    /// Each window back at its level, ordered back to front within it; frames untouched.
    func restore() {
        for entry in entries where entry.window.isVisible {
            if entry.window.level != entry.level { entry.window.level = entry.level }
            entry.window.orderFrontRegardless()
        }
    }
}

/// The display onboarding opens on: where the person is (the pointer's display), never the primary
/// display by default (Leo: "if you start on an extended display, the accessibility settings pop up on the
/// main display"; "more situations where the app forces a move to the main display").
@MainActor
enum OnboardingScreen {
    static func preferred(pointer: NSPoint = NSEvent.mouseLocation, screens: [NSScreen] = NSScreen.screens) -> NSScreen? {
        index(of: pointer, in: screens.map(\.frame)).map { screens[$0] } ?? NSScreen.main ?? screens.first
    }

    /// The index in `frames` (AppKit screen frames) holding `pointer`, nil when none does.
    nonisolated static func index(of pointer: NSPoint, in frames: [NSRect]) -> Int? {
        frames.firstIndex { NSMouseInRect(pointer, $0, false) }
    }
}
