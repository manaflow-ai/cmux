import AppKit
import CmuxNextApps
import CmuxNextPages
import CmuxNextSettings

/// The agent page host's pieces that need no view state of their own: making the page and the
/// events a new page subscriber gets. Kept off ``AgentPaneView``, whose type is at its size limit.
enum AgentPanePageHost {
    /// The page view for the bundled page in `root` (`testRoot`: a test's fixture), nil when the page host refuses that root.
    static func makePage(root: URL, testRoot: Bool = false, provider: AgentPageProvider, renderRate: AgentPaneRenderRate,
                         chromium: (any PageChromiumHosting)?, panelProvider: (any PageProvider)? = nil,
                         resources: AgentPageResources? = nil, chatModel: AgentPaneModel? = nil) -> PageWebView? {
        // The agent page's files live in this module's bundle, not the page host's.
        PageID.registerBundledRoot(root, for: PageDescriptor.agent.id)
        // A chat's rows over the pane's v2 handle (AgentPaneChatRows): the longer prefix wins.
        let chatRows = AgentPaneChatRows(model: chatModel)
        var routes = [PageRoute(prefix: AgentPageOps.namespace, provider: provider),
                      PageRoute(prefix: AgentPaneChatRows.prefix, provider: chatRows)]
        // App panels add their mounts' visible slices (`cmux.page.visibleSlice`).
        if let panels = panelProvider as? AppsPanelsPageProvider { routes += panels.routes } else if let panelProvider {
            routes.append(PageRoute(prefix: AppsPanelsPageProvider.namespace, provider: panelProvider))
        }
        // The Customize bar's verbs (`cmux.customize.run`): the bundled CLI's, on this Mac.
        routes.append(PageRoute(prefix: CustomizeChatPage.namespace, provider: CustomizeChatPage.shared))
        // The app sections' bundle images (`__appbundle/`), for this page's own mounts.
        if let resources, let panels = panelProvider as? AppsPanelsPageProvider {
            resources.appBundles = panels
            panels.servesBundleImages = true
        }
        let page = PageWebView(descriptor: .agent, root: root, testRoot: testRoot,
                               routes: routes,
                               documentAttributes: AgentPaneTunables.pageDocument.attributes,
                               options: PageEngineOptions(fullFrameRate: renderRate != .capped,
                                                                  chromiumAgentChat: AgentPaneTunables.chromium.value),
                               surface: chatModel?.newTab != nil ? .newTabPage : .agentPane,
                               // Granted video and audio, in byte ranges (`__media/`), and the
                               // chat's drawn copy (`__snapshot/`, AgentPageResources).
                               dynamicResources: resources ?? AgentPageMediaResource.shared,
                               chromium: chromium)
        // The composer menu's edits run as the page view's own responder actions.
        provider.onEdit = { [weak page] command in page?.performEdit(command.selector) }
        if let page { chatRows.watch(page) }
        // Inject `window.__cmuxNewTabContext` at document start for cold Chromium New Tab loads so the
        // page renders immediately without a post-mount `newTab.context` round trip. Guarded by
        // `sessionStorage.__cmuxBecameChat` (set only when transitioning to an actual chat session) so
        // reloading an untouched New Tab keeps synchronous injection while reloading a chat never re-injects New Tab state.
        page?.initialDocumentScript = { [weak chatModel, weak resources] in
            // The pane's theme first, for every document, so its first frame draws in it (webviews acpmux/bootTheme.ts).
            // It came only with the `theme` page event, once pane.js ran and subscribed: under load the composer drew on
            // the stylesheet's fallbacks for a second (Leo, 2026-12-09: "opening new tab under load i see unthemed empty
            // compoer for a brief second").
            let theme = AgentPanePageHost.bootThemeScript(resources?.agentTheme()) ?? ""
            guard let model = chatModel, model.sessionId == nil, var newTab = model.newTab else { return theme.isEmpty ? nil : theme }
            model.newTabSharedGeneration = nil
            newTab.start = model.startFolders.local(of: model)
            guard let json = model.newTabScriptValue(newTab, always: true) else { return theme.isEmpty ? nil : theme }
            return theme + "try{if(!sessionStorage.getItem('__cmuxBecameChat')){window.__cmuxNewTabContext=\(json);}}catch(e){window.__cmuxNewTabContext=\(json);}"
        }
        // App health names a stuck chat by its tab's title and workspace.
        page?.healthTabKey = { [weak provider] in provider?.tabKey() }
        // The chat page's setup, commit and paint as launch marks (`chat_page.*`); the first of each name is kept.
        page?.onLaunchStep = { AgentPaneLaunchTimings.shared.mark($0) }
        page?.whenPainted { AgentPaneLaunchTimings.shared.mark("chat_page.painted") }
        return page
    }

    /// The document-start script that sets the pane's theme values (the `theme` event's `agent`) as
    /// `window.__cmuxAgentTheme` (webviews acpmux/bootTheme.ts `BOOT_AGENT_THEME_GLOBAL`); nil without them.
    static func bootThemeScript(_ agent: JSONValue?) -> String? {
        guard let agent, case .object = agent else { return nil }
        var text = "window.__cmuxAgentTheme="
        agent.appendCompactText(to: &text)
        return text + ";"
    }

    /// What the old host pushed again after each load and handshake: the theme, shortcuts, preview
    /// features, the in-session status toggle, the Experiments switches, the chat's machine link, the New Tab page's chats and closed items, the
    /// edited-files card's and the composer's settings, and a non-empty customization.
    @MainActor static func currentEvents(_ view: AgentPaneView) -> [AgentPageEvent] {
        var events: [AgentPageEvent] = []
        // In the view's scope, as `applyTheme` pushes it: a reloaded chat in a workspace with its own
        // picture stays clear over it, not opaque from the app's backdrop (#28867).
        if let theme = view.performWithTheme({ AgentPageEvent.theme(view.themeTokens, surface: view.surfaceKind) }) {
            events.append(theme)
        }
        events.append(.shortcuts(view.shortcuts))
        events.append(.preview(view.previewFeatures))
        events.append(.liveTree(view.liveTree))
        events.append(AgentPaneSuggestedTasks.shared.event(for: view))
        events.append(.experiments(view.model.experiments))
        events.append(view.model.remoteControl?.event(for: view) ?? AgentPaneRemoteControl.event(nil))
        if let link = view.model.machineLink { events.append(link.event(for: view)) }
        events.append(.deviceChats(AgentPaneDeviceChat.shown(view.deviceChats, in: view)))
        events.append(view.recentlyClosed.event)
        events.append(AgentPaneNowPlaying.shared.event(for: view))
        if let tabs = view.model.attentionTabs { events += [tabs.event(for: view), tabs.places.event(for: view)] }
        if let readAloud = view.model.readAloud { events.append(readAloud.event(for: view)) }
        events.append(.editedFiles(view.editedFiles))
        events.append(.composer(view.model.composer))
        events.append(.sidebarPreviewVariant(view.model.sidebarPreviewVariant))
        events.append(.diffColors(view.model.diffColors))
        events.append(.display(view.model.display))
        events.append(.toolCards(view.model.toolCards))
        events.append(.computerUsePreview(view.model.computerUsePreview))
        if let computerUse = view.model.computerUse { events.append(computerUse.event(for: view)) }
        events.append(view.model.tabRow.event)
        let nativeSessionInfo = view.drawsSessionInfo
        view.model.sessionInfo.announced = nativeSessionInfo
        events.append(.sessionInfoHost(nativeSessionInfo))
        events.append(AgentPaneNotice.event(view.paneNotices))
        if let shown = view.model.shownSubagent ?? AgentPaneShownSubagent(reveal: view.model.pendingRevealTurn, session: view.model.sessionId),
           shown.subagent(of: view.model.sessionId) != nil {
            let tone = SubagentTabTitles.shared.tone(of: shown.subagent, of: shown.session)
            events.append(.revealTurn(AgentPaneShownSubagent.revealPrefix + shown.subagent, tone: tone, session: shown.session))
        }
        if !view.customization.isEmpty { events += AgentPageEvent.customization(view.customization) }
        return events
    }
}
