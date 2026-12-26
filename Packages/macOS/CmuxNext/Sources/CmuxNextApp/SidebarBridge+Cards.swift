import CmuxNextActions; import CmuxNextAgentLanes; import CmuxNextAgentPane; import CmuxNextCompat; import CmuxNextDaemonService
public import CmuxNextNowPlaying; import CmuxNextPages; import CmuxNextSettings; public import CmuxNextSidebar; import CmuxNextUpdater; import Foundation; import Observation; import os

extension SidebarBridge {
    func observeCards() {
        cardsObservation?.cancel()
        let nowPlaying = SidebarCardFeed.followNowPlaying(model: model, services: services)
        // The Priority view (`sidebar.priorityView.*`) ends with the cards.
        let priority = SidebarPriorityFeed(services: services).start(container.sidebarView, approvals: SidebarApprovals(environment: QuitAgents.environment(services)))
        let updateButton = SidebarCardFeed.followAvailableUpdate(container.sidebarView, updater: services.updater)
        let document: @MainActor @Sendable () -> SidebarDocStore? = { [weak services] in services?.sidebarDoc.store }
        cardsObservation = SidebarCardFeed.start(model: model, updater: services.updater, window: state, document: document, registry: services.registry, settings: services.settings, asks: services.machineAsks, setup: services.onboarding.setupNotice, restoring: { [weak services] in services?.daemon.recovery.restoringCardText })
            .cancelling(nowPlaying).cancelling(priority).cancelling(updateButton)
    }
}

extension SidebarModel: NowPlayingCardTarget {}
extension NowPlayingSource { func handle(_ intent: SidebarIntent) { if case .nowPlaying(let command) = intent { perform(command) } } }
extension NewTabNowPlayingPlayer {
    static func agentPaneTrack(_ t: NewTabNowPlayingTrack) -> AgentPaneNowPlaying.Track { .init(title: t.title, artist: t.artist, artwork: t.artwork, isPlaying: t.isPlaying, position: t.position, duration: t.duration, rate: t.rate, positionDate: t.positionDate, canPrevious: t.canPrevious, canNext: t.canNext, labels: t.labels, source: t.source) }
    static func agentPane(_ player: AgentPaneNowPlaying) -> NewTabNowPlayingPlayer { NewTabNowPlayingPlayer(setTrack: { [weak player] t in player?.track = t.map(agentPaneTrack) }, setOnCommand: { [weak player] handler in player?.onCommand = { cmd in switch cmd { case .playPause: handler(.playPause); case .previous: handler(.previous); case .next: handler(.next); case .seek(let s): handler(.seek(s)); case .open: handler(.open); case .show(let on): handler(.show(on)); case .settings: handler(.settings) } } }) }
}
/// Bottom-left cards (UPDATE-CARD, Updated!, notice/tip; What's New is the top item). Actions go back to their owners.
@MainActor enum SidebarCardFeed {
    static let updateCardID = "update"
    /// Tip notices are `tip:<tip id>`; their one button is `try`, their x's menu `UpdaterService.tipMenu`.
    static let tipPrefix = "tip:"
    static let tryActionID = "try"
    static let testFeedCardID = "test-feed"
    static let useRealFeedActionID = "use-real-feed"
    /// Announcement cards are `announcement:<id>`.
    static let announcementPrefix = "announcement:"
    static func followNowPlaying(model: SidebarModel, services: AppServices) -> Task<Void, Never> {
        let requests = services.cache.pageRequests
        NewTabNowPlaying.page = NewTabNowPlaying.Page(
            setShown: { [weak services] shown in guard let s = services?.settings else { return }; Task { do { try await s.setSetting(at: NowPlayingSettings.newTabPath, to: shown ? nil : .bool(false), by: .caller("page")) } catch { Logger(subsystem: "com.cmuxterm.app.next", category: "nowplaying").error("new tab now playing write failed: \(String(describing: error), privacy: .public)") } } },
            openSettings: { [weak registry = services.registry] in _ = registry?.perform("openSettings", invocation: ActionInvocation(arguments: ["section": .string("general"), "setting": .string(NowPlayingSettings.newTabPath.joined(separator: "."))])) })
        return model.followNowPlaying(requests.sidebarSources, dismissal: requests.nowPlayingCard, enabled: { [weak services] in services?.settings?.snapshot.nowPlaying.enabled ?? NowPlayingSettings.enabledDefault }, onNewTab: { [weak services] in services?.settings?.snapshot.nowPlaying.newTab ?? NowPlayingSettings.newTabDefault }, player: .agentPane(.shared))
    }

    /// The cards, and with `window` its top items (`SidebarModel.followTopItems`, over the app's own sidebar
    /// `document`): one task, so the bridge cancels both together. `registry` gives the tip card its action's shortcut.
    static func start(model: SidebarModel, updater: UpdaterService, window: WindowState?,
                      document: @escaping @MainActor @Sendable () -> SidebarDocStore?, registry: ActionRegistry? = nil,
                      settings: SettingsController? = nil, asks: SidebarAsks? = nil, setup: WorkStyleNotice? = nil, restoring: (@MainActor @Sendable () -> String?)? = nil, additionalTopItems: @escaping @MainActor @Sendable () -> [SidebarTransientItem] = { [] }) -> Task<Void, Never> {
        let cards = start(model: model, updater: updater, registry: registry, asks: asks, setup: setup, restoring: restoring)
        guard window != nil else { return cards }
        let whatsNew = model.followTopItems(document: document, additional: additionalTopItems)
        return Task { await withTaskCancellationHandler { await cards.value } onCancel: { cards.cancel(); whatsNew.cancel() } }
    }

    static func start(model: SidebarModel, updater: UpdaterService, registry: ActionRegistry? = nil, asks: SidebarAsks? = nil, setup: WorkStyleNotice? = nil, restoring: (@MainActor @Sendable () -> String?)? = nil) -> Task<Void, Never> {
        let (initial, later) = ObservationStream.current { (updateCard(updater), updatedCard(updater), asks?.card ?? restoring?().map { SidebarNoticeCard.restoring($0) } ?? noticeCard(updater, registry: registry, setup: setup)) }; applyCards(initial, to: model)
        return Task { for await next in later { applyCards(next, to: model) } }
    }

    private static func applyCards(_ next: (SidebarUpdateCard?, SidebarUpdatedCard?, SidebarNoticeCard?), to model: SidebarModel) {
        if model.updateCard != next.0 { model.updateCard = next.0 }; if model.updatedCard != next.1 { model.updatedCard = next.1 }; if model.noticeCard != next.2 { model.noticeCard = next.2 }
    }

    /// The sidebar footer's quiet Update Available button (``UpdaterService/availableButton``) on `view`
    /// until the task is cancelled (the window's sidebar bridge owns it).
    static func followAvailableUpdate(_ view: SidebarView, updater: UpdaterService) -> Task<Void, Never> {
        let (initial, later) = ObservationStream.current { updater.availableButton }; view.showUpdateAvailable(initial?.label)
        return Task { [weak view] in for await button in later { view?.showUpdateAvailable(button?.label) } }
    }

    /// Bottom-left card intents (UPDATE-CARD, BOTTOM-LEFT-CARDS K1).
    static func handle(_ intent: SidebarIntent, services: AppServices) {
        switch intent {
        case .installUpdate: services.updater.installClicked()
        case .downloadUpdate: services.updater.downloadClicked()
        case .setAutomaticUpdates(let on): services.updater.setAutomaticUpdates(on)
        case .openUpdateLink(let url): openUpdateLink(url, services: services)
        case .openUpdateChanges: _ = services.updater.openStagedChangelog()
        // A question waiting on the person (an agent's Cloud machine request, ``SidebarAsks``) takes its answer first.
        case .noticeAction(WorkStyleNotice.id, let action):
            services.onboarding.setupNotice.respond(to: action) { services.onboarding.showSetupModal() }
        case .dismissNotice(WorkStyleNotice.id): services.onboarding.setupNotice.dismiss()
        case .noticeAction(UpdaterService.starCardID, let action): services.updater.starCardAction(action)
        case .dismissNotice(UpdaterService.starCardID): services.updater.starPromptFinished(starred: false)
        case .noticeAction(SidebarCardFeed.classicCardID, SidebarCardFeed.classicSwitchAction):
            let updater = services.updater
            Task { _ = await updater.switchToClassic() }
        case .dismissNotice(SidebarCardFeed.classicCardID): services.updater.classicSidebar.dismiss()
        case .noticeAction(let card, let action) where !services.machineAsks.answer(card, action: action):
            noticeAction(card, action, updater: services.updater, registry: services.registry, open: { openUpdateLink($0, services: services) })
        case .dismissNotice(let card) where !services.machineAsks.answer(card, action: nil): dismissNotice(card, updater: services.updater)
        case .openWhatsNew, .dismissUpdated: route(intent, registry: services.registry, updater: services.updater)
        // The media card's x runs the menu's and the palette's Hide (one action, u2437).
        case .hideNowPlayingCard: _ = services.registry.perform("nowPlaying.hideCard", invocation: ActionInvocation(origin: .user))
        // Edit mode's Add Items (SidebarView+EditItems): Settings on the sidebar's rows (the sidebar
        // items are settings, not store items: extensibility-DESIGN.md).
        case .addItems: try? services.settingsWindow.show(section: nil, setting: "sidebar.showProjects", focus: true)
        default: break
        }
    }

    /// The "cmux Updated!" card (cx-7py7): opens What's New or dismisses.
    static func route(_ intent: SidebarIntent, registry: ActionRegistry, updater: UpdaterService) {
        switch intent { case .openWhatsNew: _ = updater.openWhatsNewForLastUpdate(); case .dismissUpdated: updater.whatsNew.dismissUpdated(); default: break }
    }

    /// The "cmux Updated!" card while it shows (nil while an update is staged
    /// or an update status shows: they have the slot).
    static func updatedCard(_ updater: UpdaterService) -> SidebarUpdatedCard? {
        guard !updater.classicSidebar.isOffered, updater.readyCard == nil, updater.card == nil, updater.testFeedURL == nil, updater.whatsNew.showsUpdatedCard else { return nil }
        return SidebarUpdatedCard(title: UpdaterService.updatedCardTitle, whatsNewTitle: UpdaterService.updatedCardWhatsNewTitle,
                                  dismissLabel: UpdaterService.updatedCardDismissLabel)
    }

    /// A link in the update card's popover (a pull request, the release
    /// notes): a browser tab in the active window's focused pane, like a
    /// Cmd-click on a terminal link; with no window it waits for one.
    static func openUpdateLink(_ url: URL, services: AppServices) {
        guard url.scheme == "https" else { return }
        if let pane = services.windows.active?.focusedPane {
            pane.newBrowserTab(url: url)
        } else {
            services.externalOpen.perform(.browserTab(url))
        }
    }

    /// A notice button: the update status's actions (Release Notes is a link `open` shows like a popover
    /// link), the update cards' x menu, Use Real Feed, an announcement's Try It, a tip's Try It and x menu.
    /// An update card's Hide and right-click choices run the palette's Snooze Update Card… (`updates.snooze`).
    static func noticeAction(_ card: String, _ action: String, updater: UpdaterService, registry: ActionRegistry, open: (URL) -> Void) {
        let option = UpdateCardCloseOption(rawValue: action), cardAction = UpdateCardAction(rawValue: action) // routed by `SidebarBridgeRules.noticeAction`
        switch SidebarBridgeRules().noticeAction(card: card, action: action, closeOption: option != nil, cardAction: cardAction != nil,
                                                 tryIt: PageDescriptor.changelogTryItActions.contains(action)) {
        case .closeUpdate:
            if let option { registry.perform("updates.snooze", invocation: ActionInvocation(arguments: ["option": .string(option.rawValue)], origin: .user)) }
        case .updateAction:
            // Cancel, Details and Release Notes run their palette rows (``UpdateHandlers/noticeRows``); where the
            // row does not run, the button acts itself, as before.
            if let row = UpdateHandlers.noticeRows.first(where: { $0.1 == cardAction }),
               registry.perform(row.0, invocation: ActionInvocation(origin: .user)) { return }
            if cardAction == .releaseNotes, let url = updater.cardReleaseNotesURL { open(url) } else if let cardAction { updater.performCardAction(cardAction) }
        case .useRealFeed: try? updater.useTestFeed(nil, pinned: false)
        case .announcementTry: updater.runAllowListedAction?(action)
        case .tip(let tip):
            // Mute Tips for 1 Day or 1 Week run their palette rows (``UpdateHandlers/tipRows``), else act here.
            if let row = UpdateHandlers.tipRows.first(where: { $0.1.rawValue == action }),
               registry.perform(row.0, invocation: ActionInvocation(origin: .user)) { return }
            updater.tipCardAction(tip, action)
        case .none: break
        }
    }

    /// A notice's x: the update status hides; an announcement or a tip never
    /// shows again. The test-feed notice has no x.
    static func dismissNotice(_ card: String, updater: UpdaterService) {
        switch SidebarBridgeRules().dismissNotice(card) { // `SidebarBridgeRules.dismissNotice`
        case .update: updater.dismissCard()
        case .announcement(let id): updater.dismissAnnouncement(id)
        case .tip(let id): updater.dismissTip(id)
        case .none: break
        }
    }

    /// The shared notice card (Lawrence 2026-10-09), one message at a time:
    /// the update status (a check's progress and result, a found update),
    /// then the active test feed, then the newest announcement, then the one-time GitHub star ask, then today's
    /// "Did you know" tip. Nil while the staged update card shows;
    /// announcements and the tip also wait for the "cmux Updated!" card.
    static func noticeCard(_ updater: UpdaterService, registry: ActionRegistry?, setup: WorkStyleNotice? = nil) -> SidebarNoticeCard? {
        if let back = updater.revertNotice { return .status(id: updateCardID, title: back.title, detail: back.detail, fraction: back.fraction, working: back.working, dismissLabel: UpdaterService.cardDismissLabel) }
        let classic = updater.classicSidebar
        if classic.isOffered { return setup?.card ?? classicCard(classic) }
        guard updater.readyCard == nil else { return nil }
        if let shown = updater.cardPresentation { return notice(shown, asked: updater.cardWaitsOnPerson) }
        if let text = updater.testFeedCardText {
            return SidebarNoticeCard(id: testFeedCardID, symbol: "testtube.2", title: text.title, detail: text.detail,
                                     actions: [SidebarNoticeCard.Action(id: useRealFeedActionID, title: text.useRealFeed)])
        }
        guard !updater.whatsNew.showsUpdatedCard else { return nil }
        if let card = setup?.card { return card }
        if let item = updater.announcements.first {
            let actions = item.action.flatMap { id in
                PageDescriptor.changelogTryItActions.contains(id) ? [SidebarNoticeCard.Action(id: id, title: UpdaterService.announcementActionTitle)] : nil
            } ?? []
            return SidebarNoticeCard(id: announcementPrefix + item.id, symbol: "megaphone", title: item.title, detail: item.detail,
                                     actions: actions, dismissLabel: UpdaterService.cardDismissLabel)
        }
        if updater.starPrompt.isOffered {
            return .starPrompt(id: UpdaterService.starCardID, title: StarPromptCenter.title, detail: StarPromptCenter.detail,
                               open: SidebarNoticeCard.Action(id: UpdaterService.starOpenAction, title: StarPromptCenter.openTitle),
                               dismissLabel: UpdaterService.cardDismissLabel, shownAction: UpdaterService.tipShownAction)
        }
        guard let tip = updater.shownTip else { return nil }
        return SidebarNoticeCard(id: tipPrefix + tip.id, eyebrow: UpdaterService.tipEyebrow, title: tip.title, detail: tip.benefit,
                                 actions: [SidebarNoticeCard.Action(id: tryActionID, title: UpdaterService.announcementActionTitle)],
                                 shortcut: registry?.shortcutDisplay(for: ActionID(rawValue: tip.action)), dismissLabel: UpdaterService.tipMenuLabel,
                                 dismissMenu: UpdaterService.tipMenu.map { SidebarNoticeCard.Action(id: $0.id, title: $0.title) }, shownAction: UpdaterService.tipShownAction, hiddenAction: UpdaterService.tipHiddenAction)
    }

    /// The update status as a notice: one model (``UpdateCard``), its icon,
    /// title, detail and actions. `asked`: the person asked to check, so the
    /// notice takes the slot from Now Playing.
    static func notice(_ shown: UpdateCardPresentation, asked: Bool = false) -> SidebarNoticeCard {
        let progress: SidebarNoticeCard.Progress? = shown.showsProgress ? (shown.progress.map { .fraction($0) } ?? .indeterminate) : nil
        // A found update gets the Hide button (remind me later on right-click); a result keeps the x.
        let closes = shown.actions.contains(.update)
        // A status card: the text starts at the card's padding, with no small glyph before it, and
        // its control sits on the right (Leo 2026-10-31: "WHY NOT JUST LEFT ALIGN THE TEXT PUT A
        // BIGGER SYMBOL ON THE RIGHT").
        var notice = SidebarNoticeCard(id: updateCardID, symbol: nil, title: shown.title, detail: shown.detail, lines: shown.lines, progress: progress,
                                 actions: shown.actions.map { SidebarNoticeCard.Action(id: $0.rawValue, title: $0.title, prominent: $0.isProminent) },
                                 trailing: shown.trailing.map { SidebarNoticeCard.Trailing(id: $0.rawValue, symbol: $0.symbol, label: $0.title) },
                                 dismissLabel: shown.dismissible ? (closes ? UpdaterService.updateCloseLabel : UpdaterService.cardDismissLabel) : nil,
                                 dismissTitle: closes && shown.dismissible ? UpdaterService.updateHideTitle : nil, dismissMenu: closes ? UpdaterService.updateCloseMenu.map(SidebarNoticeCard.Action.init) : [],
                                 userAsked: asked)
        notice.leadingSpinner = false
        return notice
    }

    /// The staged update card (UPDATE-CARD; nil while checking or downloading).
    static func updateCard(_ updater: UpdaterService) -> SidebarUpdateCard? {
        updater.classicSidebar.isOffered ? nil : updater.readyCard.map { updateCard($0) }
    }

    static let classicCardID = "classic-switch"
    static let classicSwitchAction = "switch"

    static func classicCard(_ offer: ClassicSidebarOffer) -> SidebarNoticeCard {
        SidebarNoticeCard(id: classicCardID, symbol: "arrow.uturn.backward.circle", title: offer.title, detail: offer.detail,
                          actions: [SidebarNoticeCard.Action(id: classicSwitchAction, title: offer.switchTitle, prominent: true)], dismissLabel: UpdaterService.cardDismissLabel)
    }

    /// The sidebar's card for the updater's staged `card`.
    static func updateCard(_ card: UpdateReadyCard) -> SidebarUpdateCard {
        let notes = card.notes
        let changes = notes.changes.map { SidebarUpdateCard.Change(title: $0.title, author: $0.author, linkTitle: $0.prLabel, url: $0.url) }
        return SidebarUpdateCard(
            title: card.title, detail: card.detail, workflowNotice: card.workflowNotice, seeAllTitle: card.seeAllTitle, buttonTitle: card.buttonTitle, isEnabled: !card.isInstalling,
            automaticUpdatesTitle: card.automaticUpdatesTitle, automaticUpdates: card.automaticUpdates,
            notes: SidebarUpdateCard.Notes(headline: notes.headline, keepsRunning: notes.keepsRunning,
                                           whatsChangedTitle: notes.whatsChangedTitle, changes: changes,
                                           moreTitle: notes.moreTitle, moreURL: notes.moreURL),
            closeTitle: card.isInstalling ? nil : UpdaterService.updateHideTitle, closeLabel: UpdaterService.updateCloseLabel,
            closeAction: UpdaterService.updateHideAction, closeMenu: UpdaterService.updateCloseMenu.map(SidebarNoticeCard.Action.init))
    }
}
