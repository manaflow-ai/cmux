public import Foundation

extension URL {
    /// A local web page a turn started or mentioned (a dev server on
    /// localhost), which the page's preview card shows live in a frame and
    /// opens in a cmux browser tab: an http(s) page on the loopback hosts the
    /// page's CSP `frame-src` names, with no user info. CSP cannot name an
    /// IPv6 literal, so `[::1]` does not qualify; neither the frame nor the
    /// open request reaches past the machine.
    /// Local control ports that must never be silently loaded by preview iframes or unconfirmed
    /// `browser.open` / `pane.action preview` requests (Tag Opener 17320, attention relay 17321,
    /// build cache 17322, subrouter 31415). Dev builds on 17320 still open via explicit clicked
    /// links or confirmed generative UI `openUrl` actions.
    nonisolated static let deniedPreviewPorts: Set<Int> = [17320, 17321, 17322, 31415]

    public nonisolated var isAgentPanePreview: Bool {
        guard let scheme = scheme?.lowercased(), scheme == "http" || scheme == "https",
              user == nil, password == nil,
              let host = host(percentEncoded: false)?.lowercased(),
              host == "localhost" || host == "127.0.0.1" else { return false }
        if let port, Self.deniedPreviewPorts.contains(port) { return false }
        return true
    }
}
