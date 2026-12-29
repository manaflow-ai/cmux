import CmuxMobileLive
import CmuxMobileModel
import CmuxMobileShare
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
    /// `<app bundle id>://share?job=…`: the Share extension handed a share over (ShareURL).
    case share(UUID)
    /// `cmux-dev://share-preview?state=…` and `cmux-dev://share-delivery?phase=…` (DEBUG and Demo builds
    /// only): the Share sheet in one state, or the delivery banner in one phase (SharePreview).
    case devSharePreview(String, [String: String])

    var isDevSwitch: Bool {
        if case .devSwitch = self { true } else { false }
    }

    /// What `url` opens; nil when the app opens nothing for it.
    init?(url: URL, appScheme: String? = Bundle.main.bundleIdentifier) {
        if let appScheme, let job = ShareURL.job(in: url, scheme: appScheme) {
            self = .share(job)
            return
        }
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
        if url.scheme?.lowercased() == DevSwitchCommand.scheme, let host = url.host?.lowercased(),
           host == "share-preview" || host == "share-delivery" {
            var query: [String: String] = [:]
            for item in URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [] { query[item.name] = item.value ?? "" }
            self = .devSharePreview(host, query)
            return
        }
        #endif
        if let invite = MachineInvite(url: url) {
            self = .machineInvite(invite)
        } else if let link = CmuxLink(url: url) {
            self = .link(link)
        } else {
            return nil
        }
    }
}
