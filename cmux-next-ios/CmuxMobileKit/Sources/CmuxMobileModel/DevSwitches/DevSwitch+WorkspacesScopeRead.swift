import Foundation

extension DevSwitch {
    /// How the Mac filter's stored choice (`MacFilter`) is read: from the defaults on every read
    /// (each body pass of the Workspaces page and Home asks), or once and kept until the app's
    /// defaults change. Read at launch: a change applies the next time cmux opens.
    public static let workspacesScopeRead = DevSwitch("workspaces.scopeRead", title: "Workspaces Mac Filter Read", default: "each", [
        "each": "Each time (the defaults are read on every pass)", "once": "Once (kept until the defaults change; next launch)",
    ])
}
