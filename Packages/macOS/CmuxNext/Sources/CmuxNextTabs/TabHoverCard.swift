import AppKit
import CmuxNextDesign
import CmuxNextResources
import QuartzCore

/// What a hover card shows.
enum TabHoverCardContent: Equatable {
    case tab(TabItem)
    /// A group chip: the group and its member titles in order.
    case group(TabGroupItem, memberTitles: [String])

    var id: TabID {
        switch self {
        case .tab(let item): item.id
        case .group(let group, _): .groupChip(group.id)
        }
    }
}

/// A tab strip's side of the app's hover cards (`HoverCardCoordinator`):
/// it names the strip's targets (tabs and group chips) by id, hit-tests
/// them, supplies the one reused card body, samples the active tab's CPU
/// and memory, and keeps recent thumbnails and samples so a retarget never
/// blanks the card (R131). Timing, showing and hiding belong to the
/// coordinator.
///
/// The card's size is the tab's: its title, its rows and, under Full previews, the picture frame,
/// never what lands after the card shows (user 2026-11-20, "feels jank": a sweep across loading GitHub
/// tabs flipped between a tall card with a picture and a short one without, and a memory row came and
/// went on each tab). The frame shows only for a tab whose picture is known when its card opens
/// (`TabPreviewProvider.hasPreview`: a picture kept from before, on disk across launches); a tab with
/// none gets the compact card, never an empty frame with a glyph (Leo 2026-11-22: "if the previews dont
/// show up, what's the point?"). Only a picture that fails to load folds the frame, and only a tab
/// pictured for the first time grows it. The memory row keeps a dash until a sample measures the tab.
@MainActor
final class TabHoverCardController: HoverCardSource {
    weak var previewProvider: (any TabPreviewProvider)?
    /// The strip whose targets these are.
    weak var strip: TabStripView?
    /// Samples CPU and memory of the hovered tab while its card shows (first
    /// sample when it shows: a sweep across tabs samples none), never otherwise.
    let resources = ResourceCardSampler(source: nil)
    /// Pointer rest before a tab's card opens: `HoverCardTiming.showDelay`,
    /// or `sidebar.hoverCards.delay`; read on
    /// each hover so a Settings change applies at once. Every tab waits the
    /// same, as a sidebar row does (no width scaling, cx-23e1f).
    var delay: Duration { DesignSettings.shared.hoverCardDelay }
    /// How the card's first show plays; nil reads `TabTunables.hoverCardEntrance` on each show
    /// (the tab bar playground's Hover Card page pins one per strip).
    var entrance: HoverCardEntrance?
    /// How the card moves to the next tab or chip while it shows; nil reads `TabTunables.hoverCardRetarget` on
    /// each show (the tab bar playground's Hover Card page pins one per strip). Switched in place by default
    /// (Leo 2026-11-18: "the hover preview bounces for some reason").
    var retarget: HoverCardRetarget?
    /// Like a browser's tab preview (Leo 2026-10-14): leaving the tab hides its card at once,
    /// and another tab reached within the reshow window shows its card at once.
    var leave: HoverCardLeave { .hides(reshow: HoverCardTiming.reshowWindow) }
    /// A tab's card is a preview the pointer never enters (user 2026-11-16): moving off the tab onto
    /// the card hides it, as in Chrome. A sidebar row's card stays enterable.
    var enterable: Bool { false }
    /// The app's one coordinator; the App injects it, a demo strip uses its own.
    var coordinator: HoverCardCoordinator {
        didSet {
            guard coordinator !== oldValue else { return }
            oldValue.unregister(self)
            if strip?.window != nil { coordinator.register(self) }
        }
    }

    private var body: TabHoverCardView?
    /// The other tab card view, for `HoverCardRetarget.glide` and `.crossfade` only: the next tab shows in it
    /// while the last tab's view fades out (`HoverCardPanel+Glide.swift`), and the two swap roles on the next
    /// one. Switched in place (the default) the one view takes the next tab's content: no view
    /// swap and no new constraints in the card on each tab of a sweep.
    private var spareBody: TabHoverCardView?
    /// Group chips' summary card body, reused chip to chip.
    private var groupBody: GroupHoverCardView?
    private var thumbnailTask: Task<Void, Never>?
    /// Recently hovered tabs' thumbnails.
    var thumbnails = TabThumbnailCache()
    /// Each recently hovered tab's last measured sample and when it was taken, shown
    /// until the first fresh one arrives (no placeholder flash on a retarget), and
    /// for a hibernated page what it was using.
    private var lastReports: [TabID: (report: ResourceReport, at: Date)] = [:]
    /// A hibernated page's card names what it was using only from a sample this recent.
    static let hibernatedSampleLifetime: TimeInterval = 10 * 60
    /// The time now (tests move it).
    var now: () -> Date = Date.init
    private var bodyID: HoverTargetID?
    /// Whether the shown tab's card has the picture frame: decided when the card opens on the tab, changed
    /// only by its picture's fetch (a picture known but unreadable folds it, a first picture grows it).
    private var framed = false
    /// The next card opens from hidden, not by a retarget (a glide swaps views only on a retarget).
    private var opensFresh = true
    /// A picture fetched within this long of the card showing its tab is drawn at once, never faded
    /// in over the placeholder: a fade that starts a frame after the card reads as a flicker in a sweep.
    static let instantPicture: Duration = .milliseconds(50)
    private var memoryPressure: (any DispatchSourceMemoryPressure)?

    init(coordinator: HoverCardCoordinator = HoverCardCoordinator()) {
        self.coordinator = coordinator
        #if DEBUG
        HoverCardGallery.register("tabs") { TabHoverCardGallery.cards() }
        HoverCardGallery.register("tabs-no-picture") { TabHoverCardGallery.noPictureCards() }
        #endif
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            Task { @MainActor in
                self?.thumbnails.removeAll()
                self?.lastReports.removeAll()
            }
        }
        source.activate()
        memoryPressure = source
    }

    // cx-t7hu: not an isolated deinit; its runtime hop traps when released inside an action's task-local scope.
    nonisolated deinit {
        guard Thread.isMainThread else { return } // main-proof: returns off the main thread
        MainActor.assumeIsolated {
            memoryPressure?.cancel()
        }
    }

    /// The image the card body shows now (`debug.hover_sweep`).
    var shownThumbnail: CGImage? { body?.thumbnailImage }
    /// Whether the shown card has the picture frame (`debug.hover_sweep`, tests).
    var showsPictureFrame: Bool { body?.showsThumbnail ?? false }
    /// Whether the shown card's frame shows the placeholder glyph, no picture (`debug.hover_sweep`, tests).
    var showsPlaceholder: Bool { body?.showsPlaceholder ?? false }

    static func targetID(_ id: TabID) -> HoverTargetID {
        HoverTargetID("tab:\(id.rawValue)")
    }

    /// The strip's tab id for a target id of this strip.
    private func tabID(_ id: HoverTargetID) -> TabID? {
        let raw = id.rawValue
        return raw.hasPrefix("tab:") ? TabID(String(raw.dropFirst(4))) : nil
    }

    /// This strip's tab or chip whose card shows now.
    var shownID: TabID? {
        guard let id = coordinator.machine.shownTarget?.id, let tab = tabID(id), content(for: tab) != nil else { return nil }
        return tab
    }
    var isVisible: Bool { shownID != nil }

    // MARK: HoverCardSource

    var hoverCardWindow: NSWindow? { strip?.window }

    func hoverCardHit(at screenPoint: CGPoint) -> HoverCardHit? {
        guard let strip, let window = strip.window,
              let target = self.target(at: strip.convert(window.convertPoint(fromScreen: screenPoint), from: nil))
        else { return nil }
        return HoverCardHit(
            target: HoverTarget(id: Self.targetID(target.id), window: window.windowNumber,
                                delay: target.id.isGroupChip ? DesignSettings.shared.groupHoverCard.delay : delay, leave: leave,
                                enterable: enterable),
            anchor: target.anchor
        )
    }

    /// A point in the strip on no tab (a gap, a New Tab page's tab): a shown card waits
    /// there for the next tab.
    func hoverCardBridges(at screenPoint: CGPoint) -> Bool {
        guard let strip, let window = strip.window, !strip.isHiddenOrHasHiddenAncestor else { return false }
        // Within the strip's bounds too: its visible rect can pass them (`geometryDidChange`, cx-3wu5), and a
        // point past the strip (on its tab's card, which is not enterable) is off the strip, not between tabs.
        let point = strip.convert(window.convertPoint(fromScreen: screenPoint), from: nil)
        return strip.bounds.intersection(strip.visibleRect).contains(point)
    }

    func hoverCardAnchor(for id: HoverTargetID) -> CGRect? {
        guard let tab = tabID(id) else { return nil }
        return anchor(forTab: tab)
    }

    func hoverCardBody(for id: HoverTargetID) -> HoverCardBody? {
        guard let strip, let tab = tabID(id), let content = self.content(for: tab) else { return nil }
        if let group = tab.chipGroupID, let item = strip.groups.byID[group] {
            let body = groupBody ?? GroupHoverCardView()
            groupBody = body
            body.configure(strip.groupHoverSummary(item, options: DesignSettings.shared.groupHoverCard, now: now()))
            bodyID = id
            return HoverCardBody(view: body, placement: Self.placement(for: DesignSettings.shared.tabBarPosition), themeAnchor: strip,
                                 retarget: retarget ?? TabTunables.hoverCardRetarget.value) { [weak body] in
                body?.applyColors()
            }
        }
        var body = body ?? TabHoverCardView()
        let move = retarget ?? TabTunables.hoverCardRetarget.value
        let newCard = bodyID != id
        // A glide or crossfade to the next tab while a card shows: the next tab goes in the other view, so
        // the last tab's content fades out as it was drawn, with none of the last tab's picture or samples.
        if move != .jump, newCard, !opensFresh, cardIsShowing(), let last = self.body {
            let next = spareBody ?? TabHoverCardView()
            spareBody = last
            next.resetResourceHistory()
            body = next
        }
        self.body = body
        body.configure(content)
        // Compact previews (Debug Settings `tabs.hoverPreviews`) show the facts without a thumbnail.
        let full = TabTunables.hoverPreviews.value == .full
        if case .tab = content {
            body.setResources(resources.report ?? lastReport(for: tab))
            // Full previews: the card has the picture frame only when the tab's picture is known now, so
            // no card shows an empty frame and none changes size when its picture lands.
            if newCard { framed = full && (thumbnails.image(for: tab) != nil || previewProvider?.hasPreview(for: tab) == true) }
            body.setThumbnailVisible(full && framed)
            // This tab's own picture: never the last tab's.
            if newCard { body.setThumbnail(framed ? thumbnails.image(for: tab) : nil, fades: false) }
        }
        if newCard { opensFresh = false }
        bodyID = id
        // Once per card, not on every content refresh (resource samples).
        if newCard, full, case .tab = content { loadThumbnail(for: tab) }
        // Also on a refresh while no sample runs: a hibernated tab that woke under its card is sampled from
        // then (it showed "Memory –" until the card was opened again).
        if case .tab = content, newCard || !resources.isOpen { startSampling(tab, card: id) }
        // The card hangs from its tab with no gap: it takes the tab's corners.
        return HoverCardBody(view: body, placement: Self.placement(for: DesignSettings.shared.tabBarPosition), themeAnchor: strip,
                             cornerRadius: strip.metrics.cornerRadius, entrance: entrance ?? TabTunables.hoverCardEntrance.value,
                             retarget: move) { [weak body] in
            body?.applyColors()
        }
    }

    func hoverCardActivated(_ id: HoverTargetID) {
        guard let tab = tabID(id), !tab.isGroupChip else { return }
        forgetClosedTabs()
    }

    /// The shown card's tab: sampled once a second while it shows. A hibernated page has
    /// no process to sample: its card keeps the last sample from before it hibernated.
    private func startSampling(_ tab: TabID, card id: HoverTargetID) {
        guard !tab.isGroupChip, strip?.model.tab(tab)?.isDormant != true else { return }
        resources.open(.tab(tab.rawValue)) { [weak self] report in
            guard let self else { return }
            self.rememberReport(report, for: tab)
            guard self.bodyID == id else { return }
            self.body?.setResources(report)
            self.coordinator.contentChanged(id)
        }
    }

    /// The card left `id`: sampling and a fetch in flight stop. On a
    /// retarget the body keeps what it shows until the next tab's data
    /// lands (no blank frame).
    func hoverCardDeactivated(_ id: HoverTargetID) {
        resources.close()
        thumbnailTask?.cancel()
        bodyID = nil
        // A card that hides starts its next show blank, never with this tab's image.
        // Its frame stays as it is while it fades out.
        if !cardIsShowing() {
            body?.setThumbnail(nil)
            body?.resetResourceHistory()
            opensFresh = true
        }
    }

    /// Whether a card is on screen (a deactivation then is a retarget, not
    /// a hide). Tests replace it.
    lazy var cardIsShowing: () -> Bool = { [weak self] in self?.coordinator.machine.shownTarget != nil }

    /// Closed tabs' thumbnails and samples go (at the next hover).
    private func forgetClosedTabs() {
        guard let strip else { return }
        let open = Set(strip.model.tabs.map(\.id))
        thumbnails.keep(only: open)
        lastReports = lastReports.filter { open.contains($0.key) }
    }

    /// Keeps a sample that measured the tab: a zero or unavailable one would make a
    /// hibernated page claim it was using nothing.
    private func rememberReport(_ report: ResourceReport, for tab: TabID) {
        guard let row = report.tabs.first(where: { $0.id == tab.rawValue }), TabHoverCardLines.measured(row) else { return }
        if lastReports[tab] == nil, lastReports.count >= thumbnails.maxCount { lastReports.removeAll() }
        lastReports[tab] = (report, now())
    }

    /// `tab`'s last measured sample; for a hibernated page only a recent one.
    private func lastReport(for tab: TabID) -> ResourceReport? {
        guard let last = lastReports[tab] else { return nil }
        if strip?.model.tab(tab)?.isDormant == true, now().timeIntervalSince(last.at) > Self.hibernatedSampleLifetime { return nil }
        return last.report
    }

    // MARK: Strip calls

    /// Design tokens changed: the next card rebuilds at the new sizes.
    func tokensChanged() {
        coordinator.dismiss(.action)
        body = nil
        groupBody = nil
        bodyID = nil
    }

    /// The strip's theme changed: the kept pictures show the old theme, so the next card asks again.
    func themeChanged() {
        thumbnails.removeAll()
        // A card on screen takes its tab's picture in the new theme now (it fades in).
        if let id = bodyID, coordinator.isShowing(id), let tab = tabID(id), !tab.isGroupChip,
           TabTunables.hoverPreviews.value == .full {
            loadThumbnail(for: tab)
        }
    }

    /// `id`'s title, badges or members changed.
    func refresh(_ id: TabID) {
        coordinator.contentChanged(Self.targetID(id))
    }

    private func loadThumbnail(for id: TabID) {
        guard thumbnails.image(for: id) == nil, let provider = previewProvider else { return }
        thumbnailTask?.cancel()
        let scale = strip?.window?.backingScaleFactor ?? 2
        let size = CGSize(width: TabHoverCardView.thumbnailSize.width * scale, height: TabHoverCardView.thumbnailSize.height * scale)
        let target = Self.targetID(id)
        let asked = ContinuousClock.now
        thumbnailTask = Task { [weak self] in
            let image = await provider.previewImage(for: id, maxPixelSize: size)
            guard let self, !Task.isCancelled, self.bodyID == target else { return }
            guard let image else {
                // No picture after all (a kept one unreadable): the card folds to its compact layout, never
                // an empty frame; the next hover asks again.
                if self.framed { self.framed = false; self.body?.setThumbnailVisible(false); self.coordinator.refit(target) }
                return
            }
            self.thumbnails.insert(image, for: id)
            guard self.framed else {
                // The tab's first picture (none was kept): the frame comes with it.
                self.framed = true
                self.body?.setThumbnailVisible(true)
                self.body?.setThumbnail(image, fades: false)
                self.coordinator.refit(target, animated: true)
                return
            }
            // It fills the frame the card opened with, so the card keeps its size; a picture at hand is
            // drawn at once, a slow one fades in.
            self.body?.setThumbnail(image, fades: ContinuousClock.now - asked > Self.instantPicture)
        }
    }
}

extension TabHoverCardController {
    /// Where a tab's hover card opens: below a strip at the top of its
    /// pane, above one at the bottom (`tabs.barPosition`, R109).
    static func placement(for position: TabBarPosition) -> HoverCardPlacement {
        position == .bottom ? .above : .below
    }
}
