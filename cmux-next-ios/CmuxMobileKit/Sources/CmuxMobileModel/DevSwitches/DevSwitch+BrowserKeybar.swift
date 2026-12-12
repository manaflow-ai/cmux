import Foundation

extension DevSwitch {
    /// The keys above a streamed browser page's keyboard (CmuxMobileBrowserStream `StreamKeyBarStyle`;
    /// Glass Groups ships).
    public static let browserKeybar = DevSwitch("browser.keybar", title: "Browser Key Bar", default: "groups", [
        "groups": "Glass Groups", "capsule": "One Capsule", "caps": "Key Caps",
    ])
}
