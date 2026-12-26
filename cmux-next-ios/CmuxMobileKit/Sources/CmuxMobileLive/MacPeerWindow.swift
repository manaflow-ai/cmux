#if canImport(CmuxMobileLinkFFI)
import CmuxMobileLinkFFI
#endif
import Foundation

/// The Mac's place in the supported version window, as the status line shows it: "Update
/// available" or "Reconnecting", never a generic error. Rust (`peer_window_resolve` in
/// cmux-mobile-link-ffi) decides; this reads the `version` reply and renders its line.
/// Leo, 2026-11-29: "ok well we need to add better gracefulness for all our various version
/// changes following the compatibility designs from rex".
///
enum MacPeerWindow {
    /// The status line for one `version` probe; nil inside the window.
    /// `reply` nil and `noService` false: the probe got no answer.
    nonisolated static func line(reply: [String: Any]?, answered: Bool, noService: Bool,
                                 required: [String] = []) -> String? {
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
