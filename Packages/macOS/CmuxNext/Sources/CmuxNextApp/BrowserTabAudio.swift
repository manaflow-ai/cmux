import CmuxNextActions
import CmuxNextBrowser
import CmuxNextDaemon
import CmuxNextSidebar
import CmuxNextTabs
import Foundation

/// A browser tab's sound in the tab strip and its mute actions (cx-d0d.24,
/// Chrome's tab audio indicator): a speaker while the page plays sound,
/// crossed out while the tab is muted. The page's media script mutes the
/// media of the page and the frames its scripts run in
/// (`BrowserAudioMuting`). Every entrypoint (the speaker in the strip, the
/// speaker on a sidebar row, the tab and workspace menus, the palette, the
/// CLI and MCP) runs one of the actions bound here.
@MainActor
enum BrowserTabAudio {
    /// The toggle the strip's speaker runs (`TabStripIntent.toggleAudioMute`).
    static let toggleActionID: ActionID = "toggleTabAudioMute"
    /// The toggle the sidebar row's speaker runs (`SidebarIntent.toggleWorkspaceAudio`).
    static let workspaceToggleActionID: ActionID = "workspace.toggleAudioMute"

    typealias Page = any BrowserAudioMuting & BrowserTab

    /// What the strip shows for a page in state `state`.
    static func badge(_ state: BrowserTabState?) -> TabAudio? {
        guard let state else { return nil }
        if state.isAudioMuted { return .muted }
        return state.media?.isSounding == true ? .playing : nil
    }

    /// What a sidebar row counts for a page in state `state`.
    static func rowAudio(_ state: BrowserTabState?) -> SidebarWorkspaceAudio? {
        switch badge(state) {
        case .playing?: .playing
        case .muted?: .muted
        case nil: nil
        }
    }

    /// The live page of daemon tab `key` that can mute; nil for a terminal,
    /// an agent chat or a page not loaded.
    static func page(_ key: String, in cache: TabContentCache) -> Page? {
        cache.existingBrowser(key)?.tab as? Page
    }

    /// `toggleTabAudioMute`: mutes the selected pages together, or unmutes them when all are muted.
    /// The tab strip speaker and direct calls toggle only their target.
    static func toggleMute(_ ctx: AppActionContext, _ invocation: ActionInvocation) {
        guard invocation.actsOnTabSelection else {
            guard let page = targetPage(ctx, invocation) else { return }
            page.setAudioMuted(!page.state.isAudioMuted)
            return
        }
        guard let pages = selectionPages(ctx, invocation) else { return }
        guard let muted = muteTarget(for: pages) else { return ctx.refuse(RefusalStrings.audioMuteNeedsPage) }
        for page in pages where page.state.isAudioMuted != muted { page.setAudioMuted(muted) }
    }

    /// `tab.muteAudio` (`muted`) and `tab.unmuteAudio`.
    static func setMuted(_ muted: Bool, _ ctx: AppActionContext, _ invocation: ActionInvocation) {
        guard let page = targetPage(ctx, invocation) else { return }
        if page.state.isAudioMuted != muted { page.setAudioMuted(muted) }
    }

    /// `tab.muteOtherAudio`: mutes every other page that plays sound, in
    /// every workspace and window; the target keeps its sound.
    static func muteOthers(_ ctx: AppActionContext, _ invocation: ActionInvocation) {
        guard let (tab, _) = ctx.daemonTab(invocation) else { return }
        for (key, entry) in ctx.services.cache.browsers where key != tab.id {
            guard let page = entry.tab as? Page, badge(page.state) == .playing else { continue }
            page.setAudioMuted(true)
        }
    }

    /// `workspace.toggleAudioMute` (the sidebar row's speaker): mutes the
    /// workspaces' tabs that play sound, or unmutes their muted tabs
    /// (`SidebarWorkspaceAudio.change(for:)`); several selected rows change as one, as Chrome's Mute Tabs.
    static func toggleWorkspaces(_ workspaces: [WorkspaceModel], cache: TabContentCache) throws {
        let pages = pages(of: workspaces, cache: cache)
        guard let shown = SidebarWorkspaceAudio.merge(pages.map { rowAudio($0.state) }) else {
            throw ActionFailure(message: RefusalStrings.workspaceHasNoAudio)
        }
        for page in pages {
            if let muted = shown.change(for: rowAudio(page.state)) { page.setAudioMuted(muted) }
        }
    }

    /// What the workspaces' speakers show together: playing when one plays sound, else muted
    /// when one is muted, else nil (what ``toggleWorkspaces(_:cache:)`` changes).
    static func audio(of workspaces: [WorkspaceModel], cache: TabContentCache) -> SidebarWorkspaceAudio? {
        SidebarWorkspaceAudio.merge(pages(of: workspaces, cache: cache).map { rowAudio($0.state) })
    }

    private static func pages(of workspaces: [WorkspaceModel], cache: TabContentCache) -> [Page] {
        workspaces.flatMap(\.screens).flatMap(\.panes).flatMap(\.tabs).compactMap { page($0.id, in: cache) }
    }

    /// Whether a selection has a live browser page the toggle can act on.
    static func hasSelectionPages(_ ctx: AppActionContext, _ invocation: ActionInvocation) -> Bool {
        selectionPages(ctx, invocation)?.isEmpty == false
    }

    /// The tab menu's row reads as the change it makes, using singular titles for one mutable page.
    static func targetTitle(_ registry: ActionRegistry, _ ctx: AppActionContext, _ invocation: ActionInvocation) -> String? {
        guard let target = invocation.target, target.kind == .tab else { return nil }
        let pages = if invocation.actsOnTabSelection {
            registry.withoutRefusals { selectionPages(ctx, invocation) ?? [] }
        } else {
            page(target.id, in: ctx.services.cache).map { [$0] } ?? []
        }
        guard let muted = muteTarget(for: pages) else { return nil }
        if pages.count == 1 { return registry.descriptor(for: muted ? "tab.muteAudio" : "tab.unmuteAudio")?.title }
        return muted
            ? String(localized: "tabSelection.muteAudio", defaultValue: "Mute Tabs", table: "Handlers", bundle: .module.inAppLanguage)
            : String(localized: "tabSelection.unmuteAudio", defaultValue: "Unmute Tabs", table: "Handlers", bundle: .module.inAppLanguage)
    }

    private static func selectionPages(_ ctx: AppActionContext, _ invocation: ActionInvocation) -> [Page]? {
        ctx.actionTabs(invocation)?.tabs.compactMap { page($0.id, in: ctx.services.cache) }
    }

    private static func muteTarget(for pages: [Page]) -> Bool? {
        guard !pages.isEmpty else { return nil }
        return pages.contains { !$0.state.isAudioMuted }
    }

    private static func targetPage(_ ctx: AppActionContext, _ invocation: ActionInvocation) -> Page? {
        guard let (tab, _) = ctx.daemonTab(invocation) else { return nil }
        guard let page = page(tab.id, in: ctx.services.cache) else {
            return ctx.refuse(RefusalStrings.audioMuteNeedsPage)
        }
        return page
    }
}
