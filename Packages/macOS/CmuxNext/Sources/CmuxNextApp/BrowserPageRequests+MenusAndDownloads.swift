import AppKit
import CmuxNextActions
import CmuxNextBridge
import CmuxNextBrowser
import CmuxNextDaemon

extension BrowserPageRequests {
    /// The page's right-click menu, including the host's link and share rows.
    func presentContextMenu(_ request: BrowserContextMenuRequest, of page: any BrowserTab, key: String,
                            pane: PaneModel, services: AppServices) {
        let leading = hitItems(for: request.target, tab: key)
        // WebKit shows its own menu: the rows go into it.
        if let insert = request.insertLeading { return insert(leading) }
        let target = ActionTargetRef(kind: .tab, id: key)
        let host = services.registry.makeContextMenu(for: .browserPage, target: target,
                                                     entries: services.registry.browserPageAfterEngineMenu,
                                                     implied: .browserFocused)
        let extra = BrowserProfileLinkMenu.items(for: request.target.linkURL, target: ActionTargetRef(kind: .pane, id: pane.id), machineID: services.daemon(for: pane).machineID,
                                                 services: services) + ActionRegistry.foldersLast(host.items + PageShareMenu.items(for: page.state.url))
        host.removeAllItems()
        // The engine's menu holds the page rows: Customize Menu… ends it as it ends every whole menu.
        // The engine's menu puts a separator before the extra rows; one more only after rows of ours.
        let customize = services.registry.customizeMenuItem(for: .browserPage).map { extra.isEmpty ? [$0] : [NSMenuItem.separator(), $0] } ?? []
        services.contextMenus.present(request, in: page.contentView, leading: leading, extra: extra + customize, leavingOut: BrowserContextMenuItem.leftOutChromiumRows)
    }

    func addDownload(_ item: BrowserDownload, key: String, services: AppServices) {
        downloads.add(item, tab: key, keep: !services.cache.browserTabs.isIncognitoTab(key)) { [weak services] notice in
            guard let services, let entry = services.cache.existingBrowser(key) else { return }
            // A finished download opens the Downloads popup under the tab's
            // button, as Chrome's bubble does; the notice is for a tab not on screen.
            if notice.finished, BrowserToolbarHandlers.showDownloads(for: entry, services: services, finished: true) { return }
            let chrome = entry.state
            // A blocked download offers the blocking site's Site
            // settings, where its automatic-downloads choice changes
            // (the same path as browser.download.openBlockedSiteSettings).
            let action = notice.siteSettingsOrigin.map { origin -> (title: String, run: () -> Void) in
                (title: BrowserHitStrings.siteSettings, run: { [weak self] () -> Void in _ = self?.openBlockedSiteSettings(site: origin, tab: key) })
            }
            chrome.showNotice(notice.text, action: action)
        }
    }
}
