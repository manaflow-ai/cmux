import AppKit
import CmuxNextActions
import CmuxNextBookmarks
import CmuxNextBrowser
import CmuxNextDesign
import CmuxNextHistoryDaemon
import CmuxNextSettings

/// Wires `BrowserToolbarButtonsView` presses and menus to catalog actions in `ActionRegistry`.
enum BrowserToolbarHandlers {
    /// The action a press runs (`BrowserToolbarButton.actionName`).
    static func actionID(for button: BrowserToolbarButton) -> ActionID { ActionID(rawValue: button.actionName) }

    /// The `theme` argument of `browserTheme`; a missing or unknown value follows the app.
    static func colorScheme(_ invocation: ActionInvocation) -> BrowserColorScheme {
        invocation["theme"]?.stringValue.flatMap(BrowserColorScheme.init(rawValue:)) ?? .system
    }

    static func bind(into registry: ActionRegistry, context: AppActionContext) {
        registry.bind("browser.profile.choose", run: { invocation in
            let (entry, chrome) = try context.shownPage(invocation)
            chrome.toolbarButtons.presentGlass(profileMenu(forTab: entry.key, services: context.services, scope: chrome.themeScope.fullStrength), from: .profile)
        })
        registry.bind("browser.media.show", run: { invocation in
            let (_, chrome) = try context.shownPage(invocation)
            chrome.toolbarButtons.present(BrowserMediaMenu.menu(context.services, rows: chrome.toolbarButtons.mediaRows), from: .media)
        })
        registry.bind("browser.downloads.show", run: { invocation in
            let entry = try context.page(invocation)
            showDownloads(for: entry, services: context.services, finished: false)
        })
        registry.bind("browser.overflow.menu", run: { invocation in
            let (entry, chrome) = try context.shownPage(invocation)
            chrome.toolbarButtons.presentGlass(overflowMenu(for: entry, services: context.services), from: .overflow)
        })
    }

    /// Wires a new browser page's buttons (`TabContentCache.onBrowserEntryCreated`).
    static func install(on entry: BrowserEntry, services: AppServices) {
        let key = entry.key
        entry.state.onToolbarPress = { [weak services, weak entry] button in
            guard let services, let entry else { return }
            press(button, entry: entry, registry: services.registry)
        }
        entry.state.configureToolbar = { [weak services] buttons in
            buttons.shortcutHint = { [weak services] button in
                guard [.media, .zoom, .favorites, .downloads, .designMode, .devTools].contains(button) else { return nil }
                return services?.registry.shortcutDisplay(for: actionID(for: button))
            }
            buttons.downloads = { [weak services] in
                services?.cache.pageRequests.downloads.toolbarSummary(forTab: key) ?? BrowserToolbarDownloads()
            }
            buttons.media = { [weak services] in services?.cache.pageRequests.media.toolbar.value ?? BrowserToolbarMedia() } // one value, never every page
            buttons.pins = { [weak services] in services?.settings.map(BrowserToolbarButtonsSetting.current)?.pinned ?? BrowserToolbarButtonsSetting.fallback }
        }
        entry.state.profileName = profileName(forTab: key, services: services)
        // The omnibar's "Focus Mode" badge leaves focus mode (the action's one path).
        entry.state.onFocusModeBadgePress = { [weak services, weak entry] in
            guard let services, let entry else { return }
            services.registry.perform("toggleBrowserFocusMode", invocation: ActionInvocation(target: tabTarget(entry), origin: .user))
        }
    }

    /// Opens (or closes) the Downloads popup under `entry`'s Downloads button; returns false if hidden.
    @discardableResult
    static func showDownloads(for entry: BrowserEntry, services: AppServices, finished: Bool) -> Bool {
        guard let buttons = entry.chrome?.toolbarButtons else { return false }
        let target = tabTarget(entry)
        let showFolder = { [weak services] in
            _ = services?.registry.perform("browser.downloads.showFolder", invocation: ActionInvocation(target: target, origin: .user))
        }
        let list = services.cache.pageRequests.downloads
        buttons.refresh()
        if finished { return BrowserDownloadsPopup.shared.showFinished(list, registry: services.registry, buttons: buttons, showFolder: showFolder) }
        BrowserDownloadsPopup.shared.toggle(list, registry: services.registry, buttons: buttons, showFolder: showFolder)
        return true
    }

    static func press(_ button: BrowserToolbarButton, entry: BrowserEntry, registry: ActionRegistry) {
        let target = tabTarget(entry)
        if button == .theme {
            return entry.chrome?.toolbarButtons.present(registry.makeBrowserThemeMenu(target: target), from: .theme) ?? ()
        }
        if button == .zoom, let buttons = entry.chrome?.toolbarButtons, buttons.hidesZoomButton {
            return buttons.presentGlass(zoomPopoverMenu(for: entry, registry: registry), from: .zoom)
        }
        registry.perform(actionID(for: button), invocation: ActionInvocation(target: target, origin: .user))
    }

    /// Compact 1-row Zoom popover anchored under the omnibar's `140%` pill (`[ − ] 140% [ + ] | [ ↺ ]`).
    static func zoomPopoverMenu(for entry: BrowserEntry, registry: ActionRegistry) -> NSMenu {
        let buttons = entry.chrome?.toolbarButtons
        return registry.makeBrowserZoomMenu(tabKey: entry.key) { buttons?.zoomRow($0) }
    }

    static func profileName(forTab key: String, services: AppServices) -> String {
        services.browserProfiles.toolbarBadge(forTab: key).name // an incognito tab's says Incognito, as its disc
    }

    private static func tabTarget(_ entry: BrowserEntry) -> ActionTargetRef {
        ActionTargetRef(kind: .tab, id: entry.key)
    }

    /// The profile button's menu (`ActionRegistry.makeBrowserProfileMenu`) on cmux's glass (`GlassMenu`).
    static func profileMenu(forTab key: String, services: AppServices, style: BrowserProfileMenuStyle? = nil, profileSwitchAction: ActionID = "browserProfile.moveTab", scope: ThemeScope = .app) -> NSMenu {
        let profiles = services.browserProfiles, ordered = profiles.ordered, incognito = services.cache.browserTabs.isIncognitoTab(key)
        let current = incognito ? "" : (services.cache.tabModel(key).map(profiles.profileID(ofTab:)) ?? BrowserProfileRecord.defaultID)
        let workspace = services.workspaceID(ofTab: key), now = services.palette.model.now(), frecency = services.palette.model.frecency
        var header = profiles.toolbarBadge(forTab: key).menuHeader(BrowserProfileCascade.source(tabProfile: incognito ? BrowserProfileRecord.defaultID : current, workspace: profiles.workspaceDefault(workspace), room: profiles.roomDefault(workspace), appDefault: profiles.defaultProfileID, known: profiles.isKnown), scope: scope)
        var images = BrowserProfileBadge.menuImages(ordered, scope: scope)
        for r in ordered { if let img = IconAssetImages.shared.menuImage(r.icon, owner: services.machines.local, side: MenuMetrics.iconSize) { images[r.id] = img } }
        if !incognito, let currentImage = images[current] { header.image = currentImage }
        let openIDs = services.daemon.store.workspaces.flatMap(\.screens).flatMap(\.panes).flatMap(\.tabs).filter { $0.kind == .browser }.map(profiles.profileID(ofTab:))
        let scores = ActionRegistry.combineBrowserProfileScores(frecency: Dictionary(uniqueKeysWithValues: ordered.map { ($0.id, frecency.score(for: "browserProfile:\($0.id)", at: now)) }), openTabProfiles: openIDs)
        return services.registry.makeBrowserProfileMenu(tabKey: key, current: current, profiles: ordered.map { ($0.id, $0.name) }, profileActions: !incognito, header: header, workspace: incognito ? nil : workspace, style: style ?? .card, images: images, profileSwitchAction: incognito ? "browserProfile.newWindow" : profileSwitchAction, usageScores: scores)
    }

    /// The More menu (`ActionRegistry.makeBrowserMoreMenu`) on glass with live Recent Tabs and Bookmarks.
    static func overflowMenu(for entry: BrowserEntry, services: AppServices) -> NSMenu {
        overflowMenu(for: entry, registry: services.registry, settings: services.settings,
                     extras: moreMenuExtras(forTab: entry.key, services: services))
    }

    static func moreMenuExtras(forTab key: String, services: AppServices) -> BrowserMoreMenuExtras {
        let tabProfile = services.browserProfiles.engineProfile(forTab: key)
        let entries = DaemonClosedHistory.isServed(in: services) ? DaemonClosedHistory.newestOnce(DaemonClosedHistory.entries(DaemonClosedHistory.allKinds, in: services).filter { DaemonClosedItem.isWorthReopening($0.item) }) { ($0.item, $0.daemon.machineID) } : []
        let recent = entries.compactMap { entry -> BrowserMoreMenuRecentEntry? in
            let tabs = DaemonClosedItem.realBrowserTabs(in: entry.item).map { BrowserMoreMenuRecentEntry.Tab(title: $0.title, url: $0.url, profileID: $0.profileID.flatMap { services.browserProfiles.isKnown($0) ? $0 : nil }) }
            return tabs.isEmpty ? nil : BrowserMoreMenuRecentEntry(historyID: DaemonClosedHistory.historyID(entry.item.id), tabs: tabs)
        }
        let bmProfile = services.bookmarks.profile(ofTab: key)
        return services.registry.makeBrowserMoreMenuExtras(
            recentClosed: recent,
            favicon: { raw, pid in URL(string: raw).flatMap { services.siteFavicon($0, profile: BrowserProfileRecord.engineProfile(for: pid) ?? tabProfile) }.map { NSImage(cgImage: $0.cgImage, size: NSSize(width: 16, height: 16)) } },
            bookmarkProfile: bmProfile, barRootID: BookmarkRoot.bar.rawValue, otherRootID: BookmarkRoot.other.rawValue,
            otherBookmarksTitle: BookmarkStrings.otherBookmarks, emptyFolderTitle: BookmarkStrings.emptyFolder, openAllTitle: BookmarkStrings.openAll,
            bookmarkChildren: { [weak services] folderID in
                guard let services else { return [] }
                return services.bookmarks.tree(bmProfile).children(of: folderID).map {
                    BrowserMoreMenuBookmarkNode(id: $0.id, title: $0.displayTitle, url: $0.url, isFolder: $0.isFolder, icon: $0.isFolder ? services.bookmarks.folderIconImage(of: $0, side: 16, awaiting: true) : services.bookmarks.favicon(of: $0, profile: bmProfile, fetching: true).map { NSImage(cgImage: $0.cgImage, size: NSSize(width: 16, height: 16)) })
                }
            }
        )
    }

    static func overflowMenu(for entry: BrowserEntry, registry: ActionRegistry, settings: SettingsController?,
                             extras: BrowserMoreMenuExtras = BrowserMoreMenuExtras()) -> NSMenu {
        let buttons = entry.chrome?.toolbarButtons
        var entries: [ContextMenuEntry] = entry.chrome?.offersExtensionsMenuInMore == true ? [.action("browser.extensions.menu")] : []
        entries += (buttons?.menuButtons ?? []).compactMap { button -> ContextMenuEntry? in
            switch button {
            case .devTools: .action("toggleBrowserDeveloperTools")
            case .profile: .action("browser.profile.choose")
            case .theme: .choices("browserTheme")
            case .media: buttons?.hasContent(.media) == true ? .action("browser.media.show") : nil
            case .designMode, .zoom, .favorites, .downloads, .overflow: nil
            }
        }
        let pin = BrowserToolbarButtonsSetting.menuToggle(settings)
        let show = buttons?.showInToolbarItem(enabled: pin.enabled) { [weak registry] in runToolbarPin($0.rawValue, registry: registry, fallback: pin.toggle) }
        return registry.makeBrowserMoreMenu(tabKey: entry.key, buttons: entries, chromium: entry.tab.engineKind == .cef,
                                            toolsFooter: show.map { [$0] } ?? [], extras: extras) { buttons?.zoomRow($0) }
    }
}

/// Palette rows for hand-built browser and tab bar menus (`browser.toolbar.togglePin`, `browser.goToHistoryEntry`, `browser.download.*`).
extension BrowserToolbarHandlers {
    static let downloadActions: [ActionID] = [
        "browser.download.open", "browser.download.reveal", "browser.download.togglePause",
        "browser.download.retry", "browser.download.cancel", "browser.download.copyLink",
    ]

    static func bindMenuRows(into registry: ActionRegistry, context: AppActionContext) {
        bindDownloads(into: registry, list: { context.services.cache.pageRequests.downloads })
        bindBackForward(into: registry, page: { BrowserHitHandlers.page($0, context) })
        bindToolbarPin(into: registry, settings: { [weak services = context.services] in services?.settings })
        PaneToolbar.bindTogglePin(into: registry, settings: { [weak services = context.services] in services?.settings })
    }

    /// Pin or Unpin Browser Toolbar Button… (`button`: a ``BrowserToolbarButton`` id).
    static func bindToolbarPin(into registry: ActionRegistry, settings: @escaping @MainActor () -> SettingsController?) {
        registry.bindEffect("browser.toolbar.togglePin", isEnabled: { settings().map { !BrowserToolbarButtonsSetting.isManaged(in: $0) } ?? false }, effect: { invocation in
            guard let settings = settings(), let button = invocation["button"]?.stringValue.flatMap(BrowserToolbarButton.init(rawValue:)), button.isPinnable else { return .done }
            BrowserToolbarButtonsSetting.toggle(button.rawValue, in: settings)
            return .done
        })
        let other = registry.argumentSuggestions
        registry.argumentSuggestions = { source in
            guard source == ActionSuggestions.browserToolbarButtons else { return other?(source) ?? [] }
            let pinned = settings().map { BrowserToolbarButtonsSetting.current($0).pinned } ?? []
            return BrowserToolbarButton.pinnable.map { ActionEnumCase(value: $0.rawValue, title: $0.pinTitle, symbol: pinned.contains($0.rawValue) ? "pin.fill" : "pin") }
        }
    }

    static func runToolbarPin(_ button: String, registry: ActionRegistry?, fallback: (String) -> Void) {
        if registry?.perform("browser.toolbar.togglePin", invocation: ActionInvocation(arguments: ["button": .string(button)], origin: .user)) != true { fallback(button) }
    }

    static func bindDownloads(into registry: ActionRegistry, list: @escaping @MainActor () -> BrowserDownloadList) {
        for id in downloadActions {
            registry.bindEffect(id, isEnabled: { !list().items.isEmpty }, effect: { invocation in
                let downloads = list(), wanted = invocation["download"]?.stringValue
                guard let download = downloads.items.first(where: { $0.id.uuidString == wanted }), BrowserDownloadsMenu.perform(id, on: download, list: downloads) else { return .refused(BrowserHitStrings.downloadUnavailable) }
                return .done
            })
        }
        let other = registry.argumentSuggestions
        registry.argumentSuggestions = { source in
            guard source == ActionSuggestions.browserDownloads else { return other?(source) ?? [] }
            return list().items.reversed().map { ActionEnumCase(value: $0.id.uuidString, title: $0.filename, subtitle: BrowserDownloadsMenu.status($0)) }
        }
    }

    /// Go Back or Forward to… on `page(invocation)` (the invocation's tab, else the focused one).
    static func bindBackForward(into registry: ActionRegistry, page: @escaping @MainActor (ActionInvocation) -> (any BrowserTab)?) {
        let listing = { @MainActor (invocation: ActionInvocation) -> (any BrowserBackForwardListing)? in
            page(invocation) as? any BrowserBackForwardListing
        }
        registry.bindEffect("browser.goToHistoryEntry", effect: { invocation in
            guard let tab = listing(invocation), let list = tab.navigationList() else { return .refused(MiscHandlerStrings.noBrowser) }
            // The offset is typed text: an addition that overflows (Int.max past a nonzero current) is no entry, not a trap.
            guard let offset = invocation["entry"]?.stringValue.flatMap({ Int($0) }), offset != 0,
                  case let (index, overflow) = list.current.addingReportingOverflow(offset), !overflow,
                  list.entries.indices.contains(index) else {
                return .refused(BrowserHitStrings.historyNoEntry)
            }
            tab.goToEntry(offset: offset)
            return .done
        })
        // Left out where the tab has no earlier or later page (the menus show only then).
        ActionTargetVisibility.gate("browser.goToHistoryEntry", in: registry) { invocation in
            guard let list = listing(invocation)?.navigationList() else { return MiscHandlerStrings.noBrowser }
            return list.back.isEmpty && list.forward.isEmpty ? BrowserHitStrings.historyNoEntry : nil
        }
        let other = registry.argumentSuggestions
        registry.argumentSuggestions = { source in
            guard source == ActionSuggestions.browserBackForwardEntries else { return other?(source) ?? [] }
            guard let list = listing(ActionInvocation())?.navigationList() else { return [] }
            return (list.back + list.forward).map { row in
                ActionEnumCase(value: String(row.offset), title: row.entry.menuTitle, subtitle: row.entry.url?.absoluteString)
            }
        }
    }
}
