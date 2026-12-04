import Foundation

extension DevSwitch {
    /// The spinners (CmuxSpinner): one style for every role, or Per role (each `ui.spinner.<role>`
    /// below). Applies live to every SwiftUI spinner on screen; a UIKit one reads it when it starts.
    public static let uiSpinner = DevSwitch("ui.spinner", title: "Spinner (all roles)", default: "auto", [
        "auto": "Per role", "spokes": "Spokes", "dots": "Dots", "arc": "Arc", "chevron": "Chevron (cmux)",
        "classic": "Classic (before)",
    ])
    /// Each role's style (CmuxSpinner `CmuxSpinnerRole`: its cases, and each default is the role's
    /// `standard`). Written out, one literal `DevSwitch` each, so `scripts/switch.sh` reads them.
    public static let uiSpinnerPage = DevSwitch("ui.spinner.page", title: "Spinner: page loading", default: "spokes", [
        "spokes": "Spokes", "dots": "Dots", "arc": "Arc", "chevron": "Chevron (cmux)", "classic": "Classic (before)",
    ])
    public static let uiSpinnerInline = DevSwitch("ui.spinner.inline", title: "Spinner: inline", default: "spokes", [
        "spokes": "Spokes", "dots": "Dots", "arc": "Arc", "chevron": "Chevron (cmux)", "classic": "Classic (before)",
    ])
    public static let uiSpinnerButton = DevSwitch("ui.spinner.button", title: "Spinner: button", default: "arc", [
        "spokes": "Spokes", "dots": "Dots", "arc": "Arc", "chevron": "Chevron (cmux)", "classic": "Classic (before)",
    ])
    public static let uiSpinnerThinking = DevSwitch("ui.spinner.thinking", title: "Spinner: agent thinking", default: "dots", [
        "spokes": "Spokes", "dots": "Dots", "arc": "Arc", "chevron": "Chevron (cmux)", "classic": "Classic (before)",
    ])
    public static let uiSpinnerConnecting = DevSwitch("ui.spinner.connecting", title: "Spinner: reaching a Mac", default: "arc", [
        "spokes": "Spokes", "dots": "Dots", "arc": "Arc", "chevron": "Chevron (cmux)", "classic": "Classic (before)",
    ])
}
