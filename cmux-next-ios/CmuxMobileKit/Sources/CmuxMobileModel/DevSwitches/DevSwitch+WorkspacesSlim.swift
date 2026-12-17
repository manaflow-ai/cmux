import Foundation

extension DevSwitch {
    /// Slim rows that keep every tab (list-workspaces-slim-v1, and list-workspaces-slim-v2: also without each terminal's identity):
    /// "auto" asks the Mac for both (it answers the newest it knows), "v1" asks for the first only, "off" leaves both out of the
    /// phone's request, so the same phone and Mac can be compared with and without them. Applies from the next connection;
    /// Settings → Developer → Performance shows which capabilities each list load spoke.
    public static let workspacesSlim = DevSwitch("workspaces.slim", title: "Workspaces Slim Rows", default: "auto", [
        "auto": "Ask the Mac for it", "v1": "First slim row only (compare without v2)", "off": "Off (compare without it)",
    ])
}
