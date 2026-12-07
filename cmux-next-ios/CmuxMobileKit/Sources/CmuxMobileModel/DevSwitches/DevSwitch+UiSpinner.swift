import Foundation

extension DevSwitch {
    /// The spinners (CmuxSpinner): one style for every role, or Per role (each `ui.spinner.<role>`
    /// below). Applies live to every SwiftUI spinner on screen; a UIKit one reads it when it starts.
    public static let uiSpinner = DevSwitch("ui.spinner", title: "Spinner (all roles)", default: "auto", [
        "auto": "Per role", "spokes": "Spokes", "dots": "Dots", "chevron": "Chevron (cmux)",
        "classic": "Classic (before)",
    ])
    /// Each role's style (CmuxSpinner `CmuxSpinnerRole`: its cases, and each default is the role's
    /// `standard`). Written out, one literal `DevSwitch` each, so `scripts/switch.sh` reads them.
    /// No Arc (Aziz, 2026-12-04: "too heavy"); Chevron and Classic stay only to compare here (the Mac
    /// draws Classic for every role). A stored `arc` from an earlier build reads as the default.
    public static let uiSpinnerPage = DevSwitch("ui.spinner.page", title: "Spinner: page loading", default: "spokes", [
        "spokes": "Spokes", "dots": "Dots", "chevron": "Chevron (cmux)", "classic": "Classic (before)",
    ])
    public static let uiSpinnerInline = DevSwitch("ui.spinner.inline", title: "Spinner: inline", default: "spokes", [
        "spokes": "Spokes", "dots": "Dots", "chevron": "Chevron (cmux)", "classic": "Classic (before)",
    ])
    public static let uiSpinnerButton = DevSwitch("ui.spinner.button", title: "Spinner: button", default: "spokes", [
        "spokes": "Spokes", "dots": "Dots", "chevron": "Chevron (cmux)", "classic": "Classic (before)",
    ])
    public static let uiSpinnerThinking = DevSwitch("ui.spinner.thinking", title: "Spinner: agent thinking", default: "dots", [
        "spokes": "Spokes", "dots": "Dots", "chevron": "Chevron (cmux)", "classic": "Classic (before)",
    ])
    public static let uiSpinnerConnecting = DevSwitch("ui.spinner.connecting", title: "Spinner: reaching a Mac", default: "spokes", [
        "spokes": "Spokes", "dots": "Dots", "chevron": "Chevron (cmux)", "classic": "Classic (before)",
    ])
}
