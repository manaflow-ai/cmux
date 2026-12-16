import Foundation

extension DevSwitch {
    /// The Workspaces tab's glyph in the root tab bar (CmuxMobileShell `WorkspacesTabIcon` reads it): the
    /// stacked layers it had, or one of six more distinctive marks to compare by hand (Aziz, 2026-12-15:
    /// "find something creative and distinctive that still reads instantly"). The `cmux.` ones are
    /// custom symbols (`Symbols/workspaces-symbols.py`).
    public static let tabsWorkspacesIcon = DevSwitch("tabs.workspacesIcon", title: "Workspaces Tab Icon", default: "stack", [
        "stack": "A · Terminal stack (cmux)", "panes": "B · Split panes (cmux)", "sidebar": "C · Vertical tabs (cmux)",
        "terminal": "D · Terminal on window", "windows": "E · Mac windows", "rail": "F · Sidebar squares",
        "layers": "Stacked layers (before)",
    ])
}
