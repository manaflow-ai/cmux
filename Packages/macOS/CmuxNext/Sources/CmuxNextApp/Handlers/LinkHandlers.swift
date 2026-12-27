import AppKit
import CmuxNextActions
import CmuxNextAppInstallLink
import CmuxNextDaemon; import CmuxNextDaemonService
import CmuxNextDesign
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
            if let url = URL(string: trimmed), AppInstallLink.matches(url, linkScheme: services.linkScheme) { return AppInstallLink.open(trimmed, resolveCLI: { [bundled = services.bundledCLI] in await bundled.resolve() }, runCLI: { cli, args, timeout in await BundledCLIRun.run(cli, args, timeout: timeout).map { AppInstallLinkCLIRunOutput(status: $0.status, stdout: $0.stdout, stderr: $0.stderr) } }, window: services.windows.active?.window ?? services.keyWindowSource(), presentToast: { _ = CmuxToastCenter.shared.show(CmuxToast(id: $0, message: $1, duration: $2), in: $3) }, askConsent: { await CmuxDialogCenter.shared.present(CmuxDialogSpec(title: $0, lines: $1, buttons: [.cancel($2), CmuxDialogButton(id: "install", title: $3, role: .default)], identifier: "AppInstallLink.consent"), in: $4.map { .window($0) } ?? .app).button == "install" }) }
            // A screen link (`cmux://mac-screen?device=&display=`, or `https://cmux.com/deeplink/screen?…`): that device's Screen Sharing tab.
            if let url = URL(string: trimmed), let record = MacScreenRecord(link: url, linkScheme: services.linkScheme) { return services.macScreenTabs.openAddress(record, in: nil, focus: !background) }
            if let url = URL(string: trimmed), let id = DeepLink.artifactID(url, linkScheme: services.linkScheme) { return ArtifactLink.open(id, bundled: services.bundledCLI, window: services.windows.active?.window ?? services.keyWindowSource()) { [weak services] file in if let services { _ = CmuxAppLinks.openPath(file, services: services) } } }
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
            if let key = agentTab(invocation, services: services) {
                context.copy(try services.link(agentTab: key))
                return
            }
            guard let (tab, _) = context.daemonTab(invocation) else { return }
            context.copy(try services.link(tab: tab))
        })
        // A new chat has no link until its first message: its row says so instead of an enabled row that refuses.
        context.setTargetReason("palette.copySurfaceLink") { agentTab($0, services: services).flatMap { services.agentTabs.session(of: $0) == nil ? RefusalStrings.agentTabHasNoSession : nil } }
    }

    /// The agent tab an invocation names: an explicit agent chat tab
    /// target, else the focused pane's selected tab when it is one. Nil
    /// for anything else, which the daemon tab path resolves or refuses.
    static func agentTab(_ invocation: ActionInvocation, services: AppServices) -> String? {
        let candidates: [ActionTargetRef?] = [invocation.target, invocation["tab"]?.targetValue, invocation["pane"]?.targetValue]
        let explicit: ActionTargetRef? = candidates.compactMap { $0 }.first { (target: ActionTargetRef) -> Bool in target.kind == .tab || target.kind == .pane }
        if let explicit {
            return explicit.kind == .tab && services.agentTabs.isAgentTab(explicit.id) ? explicit.id : nil
        }
        guard let selected = services.windows.active?.focusedPane?.stripModel.selectedID?.rawValue,
              services.agentTabs.isAgentTab(selected) else { return nil }
        return selected
    }
}
