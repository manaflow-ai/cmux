import Foundation

extension DevSwitch {
    /// The focused composer field's caret and the keyboard, written while on to a rolling file in the
    /// app's container, `Documents/caret-trace/` (CmuxMobileShell's `CaretTrace`,
    /// cmux-next-ios/verify/keyboard-pin.md). It draws nothing.
    public static let debugCaretTrace = DevSwitch("debug.caretTrace", title: "Caret Trace", default: "off", [
        "off": "Off", "on": "On (rolling file)",
    ])
}
