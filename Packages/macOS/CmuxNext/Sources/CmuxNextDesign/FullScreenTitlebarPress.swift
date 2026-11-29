public import AppKit
import CmuxNextDesignTokens

/// A click on a button of a full-screen window's top band that AppKit's full-screen titlebar window
/// took instead (the person, 2026-11-23: "tapping the Chief > button does nothing").
///
/// While a window is in full screen and the menu bar shows (the pointer touched the screen's top
/// edge, or the menu bar never hides), AppKit slides its titlebar window (`NSToolbarFullScreenWindow`,
/// ``WindowOverlayHost/isAppKitChrome(_:)``) down under the menu bar, over the window's own top
/// band: about 32 points under a 30 point menu bar on the person's display. The window server gives
/// the presses there to that window, so a control of the window under it, Home's name pill (its
/// center 58 points from the top) or the Chats and compose buttons, never saw the click
/// (`cmux app clicks` listed the press under `NSToolbarFullScreenWindow`).
///
/// A left press there that the titlebar window has no control for (its traffic lights keep theirs)
/// and that lands on an enabled button of the window it belongs to goes to that button: the press
/// is held, and its release on the button clicks it (`performClick`, so it highlights and sends
/// its action as a click on it does). Every other press goes on to AppKit as before.
@MainActor
public final class FullScreenTitlebarPress {
    /// The full-screen window whose top band `window` covers: its parent when `window` is AppKit's
    /// full-screen titlebar window of a window in full screen, else nil. A seam for tests (test
    /// windows are never in full screen, and AppKit's class is private).
    public var coveredWindow: (NSWindow) -> NSWindow? = { window in
        guard WindowOverlayHost.isAppKitChrome(window), let parent = window.parent,
              parent.styleMask.contains(.fullScreen) else { return nil }
        return parent
    }

    /// The button the held press is for, and the titlebar window that has it.
    private weak var pressed: NSButton?
    private weak var source: NSWindow?
    /// The rule's state (cmux-design-core `window::press::FullScreenTitlebarState`): the ids of ``pressed`` and ``source``.
    private var state = StepState()

    public init() {}

    /// Takes `event`, delivered to `window`, when it is a press (or the release of one) this routes
    /// to a button of the covered window. True when it took the event: AppKit must not get it.
    /// The rule is cmux-design-core's (`window.fullScreenTitlebarStep`); this reads the buttons and clicks.
    public func take(_ event: NSEvent, in window: NSWindow?) -> Bool {
        guard let window else { return false }
        // The rule takes nothing but a press, or a drag or release while a press is held: every other event stays here.
        guard event.type == .leftMouseDown || ([.leftMouseDragged, .leftMouseUp].contains(event.type) && state.pressed != nil)
        else { return false }
        // A freed button or window holds no press (the weak refs went nil).
        if pressed == nil { state.pressed = nil }
        if source == nil { state.source = nil }
        let holds = source === window && pressed != nil
        let under = event.type == .leftMouseDown || (event.type == .leftMouseUp && holds) ? button(under: event, in: window) : nil
        let reply: StepReply = DesignCore().value("window.fullScreenTitlebarStep", StepRequest(
            state: state, kind: event.type.pressKind, window: WindowPressRouter.id(window), buttonUnder: under.map(WindowPressRouter.id)),
            else: StepReply(state: state, taken: false, click: nil))
        state = reply.state
        let held = pressed
        if event.type == .leftMouseDown {
            pressed = reply.taken ? under : nil
            source = reply.taken ? window : nil
        } else if event.type == .leftMouseUp, reply.taken {
            pressed = nil
            source = nil
        }
        if let click = reply.click, let held, WindowPressRouter.id(held) == click { held.performClick(nil) }
        return reply.taken
    }

    /// The enabled, shown button of the covered window at `event`'s point, when the titlebar window
    /// has no control of its own there (the rule: cmux-design-core `window.fullScreenTitlebarButton`).
    private func button(under event: NSEvent, in window: NSWindow) -> NSButton? {
        // The hit tests only for a covered window: the rule answers none without one.
        guard let covered = coveredWindow(window) else { return nil }
        let titlebarHasControl = Self.control(at: event.locationInWindow, in: window) != nil
        var button: NSButton?
        if !titlebarHasControl {
            let screen = window.convertPoint(toScreen: event.locationInWindow)
            button = Self.control(at: covered.convertPoint(fromScreen: screen), in: covered) as? NSButton
        }
        let shown = button.map { CoveredButton(id: WindowPressRouter.id($0), enabled: $0.isEnabled, hidden: $0.isHiddenOrHasHiddenAncestor) }
        let id: UInt64? = DesignCore().value("window.fullScreenTitlebarButton", ButtonRequest(
            covers: true, titlebarHasControl: titlebarHasControl, button: shown), else: nil)
        return id == nil ? nil : button
    }

    /// The control under `point` (window coordinates) in `window`: the hit view or its nearest
    /// control ancestor.
    private static func control(at point: NSPoint, in window: NSWindow) -> NSControl? {
        guard let frame = window.contentView?.superview ?? window.contentView else { return nil }
        var view = frame.hitTest(frame.superview?.convert(point, from: nil) ?? point)
        while let current = view {
            if let control = current as? NSControl { return control }
            view = current.superview
        }
        return nil
    }
}

// MARK: The ops' shapes (cmux-design-core `window::press`)

extension FullScreenTitlebarPress {
    struct StepState: Codable {
        var pressed: UInt64?
        var source: UInt64?
    }

    struct StepRequest: Encodable {
        var state: StepState
        var kind: String
        var window: UInt64
        var buttonUnder: UInt64?
    }

    struct StepReply: Decodable {
        var state: StepState
        var taken: Bool
        var click: UInt64?
    }

    struct CoveredButton: Encodable {
        var id: UInt64
        var enabled: Bool
        var hidden: Bool
    }

    struct ButtonRequest: Encodable {
        var covers: Bool
        var titlebarHasControl: Bool
        var button: CoveredButton?
    }
}
