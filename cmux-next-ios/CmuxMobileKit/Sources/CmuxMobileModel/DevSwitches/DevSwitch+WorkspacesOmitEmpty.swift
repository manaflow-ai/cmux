import Foundation

extension DevSwitch {
    /// Rows without their empty fields (list-workspaces-omit-empty-v1): "auto" asks the Mac for it, "off" leaves it out of the phone's request, so the
    /// same phone and Mac can be compared with and without it. Applies from the next connection;
    /// Settings → Developer → Performance shows which capabilities each list load spoke.
    public static let workspacesOmitEmpty = DevSwitch("workspaces.omitEmpty", title: "Workspaces Omit Empty", default: "auto", [
        "auto": "Ask the Mac for it", "off": "Off (compare without it)",
    ])
}
