import CmuxMobileLive
import CmuxMobileModel
import Foundation

/// What a URL the system hands the app opens (`onOpenURL`, a universal link): a Mac's invite for a
/// new machine (the Pair Another Machine sheet, its code filled in) or a cmux link. Nothing else is
/// opened. A phone pairs with a Mac of its own account by itself (the Mac allows it), so there is
/// no Mac pairing code to open. DEBUG and Demo builds also take `cmux-dev://switch?…`, which sets a
/// developer switch (``DevSwitchCommand``) and leaves the person's navigation as it is.
enum OpenedURL: Equatable {
    /// `https://cmux.com/pair?i=…`: the Pair Another Machine sheet with the code.
    case machineInvite(MachineInvite)
    case link(CmuxLink)
    /// `cmux-dev://switch?…` (DEBUG and Demo builds only; other builds never make this case).
    case devSwitch(DevSwitchCommand)
    /// `cmux-dev://chat-send?text=…` (DEBUG and Demo builds only): the open agent chat types `text`
    /// into its composer and sends it, as a person does (`DemoDirector` `chatSend`). The live pair
    /// rig's start-on-send leg sends a first message from an unbound agent tab with it.
    case devChatSend(String)

    /// `cmux-dev://stress?preset=NAME` and `cmux-dev://perf?on=1` (DEBUG and Demo builds only): the
    /// Workspaces stress bench and the performance monitor (`PerfHub`): the link's host and query.
    case devPerf(String, [String: String])

    /// A cmux-owned pairing or attach handoff. The URL is deliberately not
    /// retained or decoded here. It is only a wake-up hint for the signed-in
    /// account pairing flow, so query values can never become an authorization
    /// or consent bypass.
    case pairingHandoff

    /// What `url` opens; nil when the app opens nothing for it.
    init?(url: URL) {
        #if DEBUG
        if let command = DevSwitchCommand(url: url) {
            self = .devSwitch(command)
            return
        }
        if url.scheme?.lowercased() == DevSwitchCommand.scheme, url.host?.lowercased() == "chat-send",
           let text = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "text" })?.value,
           !text.isEmpty {
            self = .devChatSend(text)
            return
        }
        if url.scheme?.lowercased() == DevSwitchCommand.scheme, let host = url.host?.lowercased(), host == "stress" || host == "perf" {
            var query: [String: String] = [:]
            for item in URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [] { query[item.name] = item.value ?? "" }
            self = .devPerf(host, query)
            return
        }
        #endif
        if Self.isPairingHandoff(url) {
            self = .pairingHandoff
            return
        }
        if let invite = MachineInvite(url: url) {
            self = .machineInvite(invite)
        } else if let link = CmuxLink(url: url) {
            self = .link(link)
        } else {
            return nil
        }
    }

    /// Pairing schemes are namespaced by the complete iOS bundle id. Keep this
    /// parser fail-closed and accept only cmux's release lanes plus tagged
    /// development bundles. The payload is intentionally ignored.
    private static func isPairingHandoff(_ url: URL) -> Bool {
        guard let rawScheme = url.scheme?.lowercased(),
              rawScheme.hasPrefix("cmux-ios-"),
              let host = url.host?.lowercased(), host == "pair" || host == "attach" else {
            return false
        }

        let bundleID = String(rawScheme.dropFirst("cmux-ios-".count))
        let knownReleaseBundleIDs = [
            "com.cmux.app",
            "dev.cmux.app.beta",
            "dev.cmux.app.internal",
            "dev.cmux.app.demo",
        ]
        let isTaggedDevelopmentBundle = bundleID.hasPrefix("dev.cmux.ios.")
            || bundleID.hasPrefix("dev.cmux.mobile.")
            || bundleID == "dev.cmux.mobile"
        guard knownReleaseBundleIDs.contains(bundleID) || isTaggedDevelopmentBundle else {
            return false
        }
        guard bundleID.contains("."),
              bundleID.range(of: #"^[a-z0-9](?:[a-z0-9.-]*[a-z0-9])?$"#, options: .regularExpression) != nil else {
            return false
        }
        return true
    }
}
