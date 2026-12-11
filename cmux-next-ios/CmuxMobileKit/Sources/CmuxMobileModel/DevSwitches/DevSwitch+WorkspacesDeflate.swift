import Foundation

extension DevSwitch {
    /// Compressed daemon lines (deflate-v1): "auto" asks the Mac for it, "off" leaves it out of the phone's request, so the
    /// same phone and Mac can be compared with and without it. Applies from the next connection;
    /// Settings → Developer → Performance shows which capabilities each list load spoke.
    public static let workspacesDeflate = DevSwitch("workspaces.deflate", title: "Workspaces Compression", default: "auto", [
        "auto": "Ask the Mac for it", "off": "Off (compare without it)",
    ])
}
