import AppKit
import CCmuxMotionFFI
import CmuxNextDesign

/// Selecting text while a program has the mouse (design/terminal.md, "Selecting text while a program
/// has the mouse"): Option-drag goes to Ghostty as its Shift override, and the first plain drag a
/// program takes in this terminal shows a hint once. The rule and its state are cmux-motion's
/// (`terminal_selection`, over the app FFI); this keeps the state, converts the event's keys and shows
/// the hint as a toast at the bottom of the window, like every other hint (``toastID``). As a toast it
/// offers Don't Show Again (Lawrence 2026-11-12: "for option/shift space dialog when im trying to drag over
/// terminals need a button for it to never show again"), shows for the toasts' time and holds under the
/// pointer.
@MainActor
final class TerminalSelectionHint {
    /// The hint toast's id and kind: Don't Show Again hides it in every terminal.
    static let toastID = "terminal.selectionHint"

    static var text: String {
        ModuleResourceBundle.terminal.text("terminal.selectionHint", defaultValue: "Option or Shift + drag selects text")
    }

    weak var view: NSView?
    private var state = CmuxTerminalSelection()
    private let toasts: CmuxToastCenter
    private var toast: CmuxToastHandle?

    /// - Parameter toasts: Shows the hint (the shared center in the app; tests pass their own).
    init(view: NSView?, toasts: CmuxToastCenter = .shared) {
        self.view = view
        self.toasts = toasts
    }

    /// Whether the left press held now goes as an Option selection.
    var selecting: Bool { state.selection_press }

    /// Whether a left press with `flags` needs to know if the program has the mouse (the terminal's lock).
    func pressAsksCapture(_ flags: NSEvent.ModifierFlags) -> Bool {
        cmux_terminal_selection_press_asks_capture(&state, Self.keys(flags))
    }

    /// A left press with `flags`; `captured`: the program has the mouse.
    func pressed(_ flags: NSEvent.ModifierFlags, captured: Bool) {
        _ = cmux_terminal_selection_press(&state, Self.keys(flags), captured)
    }

    /// `flags` as Ghostty gets them with a press, drag or release of an Option selection.
    func following(_ flags: NSEvent.ModifierFlags) -> NSEvent.ModifierFlags {
        Self.flags(cmux_terminal_selection_following(&state, Self.keys(flags)), keeping: flags)
    }

    /// A drag of the left press; the first one after a plain press the program took shows the hint,
    /// in a terminal that is in a window.
    func dragged() {
        guard state.hint_armed, let window = view?.window, cmux_terminal_selection_dragged(&state) else { return }
        let handle = toasts.show(CmuxToast(id: Self.toastID, message: Self.text), in: window)
        toast = handle.isDismissed ? nil : handle
    }

    /// The left button's release, after its keys went out. The hint stays for its time, so the
    /// person can reach Don't Show Again.
    func released() {
        cmux_terminal_selection_released(&state)
    }

    /// The press ended with no release (the terminal left its window mid-drag); the hint goes too.
    func ended() {
        released()
        hide()
    }

    func hide() {
        toast?.dismiss()
        toast = nil
    }

    /// The hint on screen (tests, diagnostics).
    var shownText: String? { toast.flatMap { $0.isDismissed ? nil : $0.toast.message } }

    // MARK: Keys

    private static let allKeyBits: NSEvent.ModifierFlags = [.command, .shift, .option, .control, .function]

    static func keys(_ flags: NSEvent.ModifierFlags) -> UInt32 {
        (flags.contains(.command) ? 1 : 0) | (flags.contains(.shift) ? 2 : 0) | (flags.contains(.option) ? 4 : 0)
            | (flags.contains(.control) ? 8 : 0) | (flags.contains(.function) ? 16 : 0)
    }

    /// `keys` as flags, with `flags`' other bits (Caps Lock, the numeric pad) kept. A key that goes
    /// loses its side bits too, so a right Option let go does not reach Ghostty as Alt-Right.
    static func flags(_ keys: UInt32, keeping flags: NSEvent.ModifierFlags) -> NSEvent.ModifierFlags {
        var result = flags.subtracting(allKeyBits)
        if keys & 1 != 0 { result.insert(.command) }; if keys & 2 != 0 { result.insert(.shift) }
        if keys & 4 != 0 { result.insert(.option) }; if keys & 8 != 0 { result.insert(.control) }
        if keys & 16 != 0 { result.insert(.function) }
        let gone: UInt = (result.contains(.shift) ? 0 : UInt(NX_DEVICELSHIFTKEYMASK | NX_DEVICERSHIFTKEYMASK))
            | (result.contains(.control) ? 0 : UInt(NX_DEVICELCTLKEYMASK | NX_DEVICERCTLKEYMASK))
            | (result.contains(.option) ? 0 : UInt(NX_DEVICELALTKEYMASK | NX_DEVICERALTKEYMASK))
            | (result.contains(.command) ? 0 : UInt(NX_DEVICELCMDKEYMASK | NX_DEVICERCMDKEYMASK))
        return NSEvent.ModifierFlags(rawValue: result.rawValue & ~gone)
    }
}
