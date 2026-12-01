#if canImport(CmuxMobileLinkFFI)
import CmuxMobileLinkFFI
#endif
import Foundation

/// The Mac's place in the supported version window, as the status line shows it: "Update
/// available" or "Reconnecting", never a generic error. Rust (`peer_window_resolve` in
/// cmux-mobile-link-ffi) decides; this reads the `version` reply and renders its line.
/// Leo, 2026-11-29: "ok well we need to add better gracefulness for all our various version
/// changes like how rex laid out their designs and shit".
///
/// Off by default (`enabledKey`) until tested on a real phone; off, the status line says
/// "Update cmux on this Mac" for a link-1 host as before.
enum MacPeerWindow {
    nonisolated static let enabledKey = "cmuxMobile.settings.peerWindowState"

    nonisolated static func enabled(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: enabledKey)
    }

    /// The status line for one `version` probe; nil inside the window or with the setting off.
    /// `reply` nil and `noService` false: the probe got no answer.
    nonisolated static func line(reply: [String: Any]?, answered: Bool, noService: Bool,
                                 required: [String] = [], defaults: UserDefaults = .standard) -> String? {
        guard enabled(defaults) else { return nil }
        #if canImport(CmuxMobileLinkFFI)
        let input = PeerWindowInput(
            answered: answered,
            noVersionService: noService,
            link: (reply?["link"] as? NSNumber)?.uint32Value,
            linkMin: (reply?["link_min"] as? NSNumber)?.uint32Value,
            capabilities: reply?["capabilities"] as? [String] ?? [],
            required: required
        )
        return peerWindowLine(state: peerWindowResolve(input: input))
        #else
        return nil
        #endif
    }
}
