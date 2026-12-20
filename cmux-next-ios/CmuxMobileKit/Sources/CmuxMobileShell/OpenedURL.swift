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

    /// A classic Mac's attach link can only show compatibility help. Never carry a ticket
    /// into discovery, the machine invite flow or a Mac's approval request.
    case legacyAttach

    /// What `url` opens; nil when the app opens nothing for it.
    init?(url: URL, bundleID: String? = Bundle.main.bundleIdentifier) {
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
        if url.scheme?.lowercased().hasPrefix("cmux-ios-") == true {
            // Match the entire route for this installation, without parsing the opaque query.
            guard let bundleID, !bundleID.isEmpty, url.fragment == nil,
                  url.absoluteString.prefix(while: { $0 != "?" }).lowercased() == "cmux-ios-\(bundleID.lowercased())://attach"
            else { return nil }
            self = .legacyAttach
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
}
