import AppKit
import CmuxNextActions
import CmuxNextAppInstallLink
import CmuxNextDaemon
import CmuxNextMacScreen
import Foundation

/// cmux:// links: `link.open`, the one resolution path every link takes,
/// and Copy Link on a workspace, pane or tab, which writes the running
/// build's scheme and the object's durable resource id.
enum LinkHandlers {
    static func bind(into registry: ActionRegistry, context: AppActionContext) {
        let services = context.services
        registry.bind("link.open", run: { invocation in
            let text = invocation["url"]?.stringValue ?? ""
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            // Read before anything moves: a run this client's user did not
            // start (a script, an agent) still navigates, as it asked, but
            // never takes the key window.
            let background = invocation["background"]?.boolValue == true || !ActionRunScope.viewChangeAllowed()
            // `<scheme>://stashed` (from another app, Open Link…) is Stashed Tabs; cmux.com's Open in cmux (`<scheme>://apps|setups/install?…`) asks, then installs.
            if let url = URL(string: trimmed), url.scheme?.caseInsensitiveCompare(services.linkScheme) == .orderedSame, url.host()?.lowercased() == "stashed" {
                _ = try StashHandlers.show(services, focus: !background); return
            }
            if let url = URL(string: trimmed), let draft = DeepLink.buildDraft(for: url, linkScheme: services.linkScheme) { // Fork and customize: a new chat, its ask unsent
                return _ = registry.perform(DeepLink.buildChatAction, invocation: ActionInvocation(arguments: ["draft": .string(draft)], origin: .user))
            }
            if let url = URL(string: trimmed), AppInstallLink.matches(url, linkScheme: services.linkScheme) { return AppInstallLink.open(trimmed, bundled: services.bundledCLI, window: services.windows.active?.window ?? services.keyWindowSource()) }
            // A screen link (`cmux://mac-screen?device=&display=`, or `https://cmux.com/deeplink/screen?…`): that device's Screen Sharing tab.
            if let url = URL(string: trimmed), let record = MacScreenRecord(link: url, linkScheme: services.linkScheme) { return services.macScreenTabs.openAddress(record, in: nil, focus: !background) }
            if let url = URL(string: trimmed), let reference = DeepLink.agentReference(url, linkScheme: services.linkScheme) { // a footer's `cmux://agent?id=aid-…`
                return try DeepLinkNavigator(services: services).openAgentLink(nil, bare: reference, background ? .bringForward : .raise, asking: true)
            }
            guard let url = URL(string: trimmed), let parsed = DeepLink.read(url, scheme: services.linkScheme) else {
                throw ActionFailure(message: RefusalStrings.linkNotRecognized(text))
            }
            try DeepLinkNavigator(services: services).open(parsed.link, background: background, beside: invocation["source"]?.stringValue)
            // A parameter cmux does not use never costs an agent link its chat: it opens, and a
            // toast names what was left out, so a stray `?cwd=…` is visible instead of silent.
            // Only this kind, and only after it opened: the older kinds have always ignored
            // their extra parameters (a shared `?utm_source=…`, nightly's `stable_*_id`), and a
            // link that refused shows why it refused instead.
            // It is a notice in the window the reader is in, so a run this user did not start
            // (`background`) and one whose caller collects what the run said instead of showing
            // it (`isCapturingRefusal`: the socket, the CLI) show no HUD. Not
            // `refusalHasCaller`, which also covers a reporting run such as the palette's: that
            // one only shows a reason `refuse()` reported, which this notice is not, so gating on
            // it would leave Open Link… from the palette with no word of a stray parameter.
            if case .agent = parsed.link.target, !background, !registry.isCapturingRefusal,
               let notice = RefusalStrings.linkParametersIgnored(parsed.ignoredParameters,
                                                                 used: parsed.link.usedParameters) {
                services.refusalHUD.show(notice, in: services.windows.active?.window ?? services.keyWindowSource())
            }
        })
        // Every selected row, one link per line, as classic's Copy Workspace Links (#27709).
        registry.bindEffect("palette.copyWorkspaceLink", requires: nil, effect: { invocation in
            context.copy(try WindowMembershipHandlers.rowTargets(invocation, context).map { try services.link(workspace: $0) }.joined(separator: "\n"))
            return .done
        })
        registry.bind("palette.copyPaneLink", run: { invocation in
            guard let pane = context.daemonPane(invocation) else { return }
            context.copy(try services.link(pane: pane))
        })
        registry.bind("palette.copySurfaceLink", run: { invocation in
            // An agent tab's link is its chat's: `cmux://session/<id>`.
            if let tab = agentTab(invocation, context: context) {
                context.copy(try services.link(agentTab: tab.id, machineID: tab.machineID))
                return
            }
            guard let (tab, _) = context.daemonTab(invocation) else { return }
            context.copy(try services.link(tab: tab))
        })
        // A new chat has no link until its first message: its row says so instead of an enabled row that refuses.
        context.setTargetReason("palette.copySurfaceLink") { invocation in
            guard let tab = agentTab(invocation, context: context),
                  services.agentTabs.session(of: tab.id, machine: tab.machineID) == nil else { return nil }
            return RefusalStrings.agentTabHasNoSession
        }
    }

    /// The targeted chat tab, or the selected chat in the targeted or focused pane.
    /// Keep its machine with the tab ID because forks retain tab IDs.
    static func agentTab(_ invocation: ActionInvocation, context: AppActionContext) -> (id: String, machineID: String?)? {
        let target: (id: String, machineID: String?)
        if let tab = context.explicitTarget(invocation, kinds: [.tab]) {
            target = (tab.id, invocation.targetMachineID)
        } else {
            let pane = context.registry.withoutRefusals { context.paneController(invocation) }
            guard let pane, let selected = pane.stripModel.selectedID else { return nil }
            target = (selected.rawValue, pane.daemon.machineID)
        }
        guard context.services.agentTabs.isAgentTab(target.id, machine: target.machineID) else { return nil }
        return target
    }
}
