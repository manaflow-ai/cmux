import CmuxNextControl
import CmuxNextPageContract
import os

/// App health's page and renderer feed (the shared health contract, kinds `page` and `renderer`):
/// the page views' reports (``PageHealthFeed``) become the health model's signals, and its
/// `reloadPage` / `restartRenderer` go back to the page view.
@MainActor
final class AppHealthPageFeed: PageHealthFeed {
    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "app.health")
    private let health: AppHealth
    private let allPages: @MainActor () -> [any PageHealthTarget]
    /// Pages that beat at least once, and the visibility each was last reported with.
    private var shown: [ObjectIdentifier: Bool] = [:]
    /// Each timed page's handled count at its last beat.
    private var lastHandled: [ObjectIdentifier: UInt64] = [:]
    /// Timed pages with a key or click since their last beat.
    private var inputSinceBeat: Set<ObjectIdentifier> = []
    /// Pages whose Chromium renderer has a part (it once stopped answering).
    private var renderers: Set<ObjectIdentifier> = []
    /// Crashed pages whose host shows the crash notice (`reloadsAfterCrash` off): the
    /// notice's Reload is the person's, so health does not time them until a document loads again.
    private var showingCrashNotice: Set<ObjectIdentifier> = []

    init(health: AppHealth, allPages: @escaping @MainActor () -> [any PageHealthTarget]) {
        self.health = health
        self.allPages = allPages
        // A probe answers from this feed (the page's beat); every other page repair is the page view's.
        health.setRepair(.page) { [weak self] action in
            guard let self else { return false }
            if action.action == .probePage { return await self.probe(action) }
            return await self.repair(action)
        }
        health.setRepair(.renderer) { [weak self] action in await self?.repair(action) ?? false }
        let hang: AppHealth.Injector = { [weak self] id, fault in await self?.inject(id, fault: fault) ?? false }
        health.setInjector(.page, hang)
        health.setInjector(.renderer, hang)
    }

    func pageBeat(_ page: any PageHealthTarget, handled: UInt64, resting: Bool) {
        let key = ObjectIdentifier(page), id = page.healthPartID
        if shown[key] == nil {
            let visible = timedVisible(page)
            shown[key] = visible
            followSight(of: page)
            health.register(id, kind: .page, label: AppHealthStrings.pageLabel(resource: page.healthResource, fallback: page.healthLabel), visible: visible)
        } else {
            pageVisibilityChanged(page)
        }
        lastHandled[key] = handled
        health.beat(id, rest: resting)
        if inputSinceBeat.remove(key) != nil { health.input(id, sent: handled, handled: handled) }
    }

    var takesRestBeats: Bool { health.takesRestBeats }

    func pageInput(_ page: any PageHealthTarget) {
        let key = ObjectIdentifier(page)
        guard shown[key] != nil, inputSinceBeat.insert(key).inserted else { return }
        let handled = lastHandled[key] ?? 0
        health.input(page.healthPartID, sent: handled + 1, handled: handled)
    }

    func pageVisibilityChanged(_ page: any PageHealthTarget) {
        let key = ObjectIdentifier(page)
        guard let was = shown[key] else { return }
        followSight(of: page)
        let visible = timedVisible(page)
        guard visible != was else { return }
        shown[key] = visible
        health.visibility(page.healthPartID, visible: visible)
        if renderers.contains(key) { health.visibility(Self.rendererID(page), visible: visible) }
    }

    func pageNavigationStarted(_ page: any PageHealthTarget) {
        let key = ObjectIdentifier(page)
        guard shown[key] != nil else { return }
        lastHandled[key] = 0
        inputSinceBeat.remove(key)
        health.event(page.healthPartID, .navigationStarted)
    }

    func pageLoaded(_ page: any PageHealthTarget) {
        health.event(AppHealth.pageHostID, .loaded)
        let key = ObjectIdentifier(page)
        guard shown[key] != nil else { return }
        lastHandled[key] = 0
        health.event(page.healthPartID, .loaded)
        if showingCrashNotice.remove(key) != nil { pageVisibilityChanged(page) }
    }

    func pageLoadFailed(_ page: any PageHealthTarget) {
        health.event(AppHealth.pageHostID, .loadFailed)
    }

    func pageCrashed(_ page: any PageHealthTarget) {
        let key = ObjectIdentifier(page)
        guard shown[key] != nil else { return }
        guard page.reloadsAfterCrash else {
            showingCrashNotice.insert(key)
            pageVisibilityChanged(page)
            return
        }
        health.event(page.healthPartID, .crashed)
    }

    func pageBusy(_ page: any PageHealthTarget) {
        guard shown[ObjectIdentifier(page)] == true else { return }
        health.event(page.healthPartID, .busy)
    }

    func pageRenderer(_ page: any PageHealthTarget, unresponsive: Bool) {
        let key = ObjectIdentifier(page), id = Self.rendererID(page)
        if unresponsive, renderers.insert(key).inserted {
            health.register(id, kind: .renderer, label: AppHealthStrings.pageLabel(resource: page.healthResource, fallback: page.healthLabel), visible: page.isShownForHealth)
        }
        guard renderers.contains(key) else { return }
        health.event(id, unresponsive ? .unresponsive : .responsive)
    }

    func pageClosed(_ page: any PageHealthTarget) {
        let key = ObjectIdentifier(page)
        if shown.removeValue(forKey: key) != nil { health.unregister(page.healthPartID) }
        if renderers.remove(key) != nil { health.unregister(Self.rendererID(page)) }
        lastHandled[key] = nil
        inputSinceBeat.remove(key)
        showingCrashNotice.remove(key)
    }

    /// Whether health times the page now: the person can see it and no crash notice stands in for it.
    private func timedVisible(_ page: any PageHealthTarget) -> Bool {
        page.isShownForHealth && !showingCrashNotice.contains(ObjectIdentifier(page))
    }

    /// Follows the occlusion of the page's window (one follower per window; a page that moved to
    /// another window brings its new one).
    private func followSight(of page: any PageHealthTarget) {
        page.followHealthSight(owner: self) { [weak self] in self?.refreshVisibility() }
    }

    /// A window's occlusion changed: each timed page reports its visibility again (only changes reach the model).
    private func refreshVisibility() {
        for page in allPages() where shown[ObjectIdentifier(page)] != nil { pageVisibilityChanged(page) }
    }

    static func rendererID(_ page: any PageHealthTarget) -> String { "renderer:\(page.healthInstanceID)" }

    /// The page a part id names (`page:<instance>`, `renderer:<instance>`).
    func page(forPart id: String) -> (any PageHealthTarget)? {
        guard let instance = id.split(separator: ":").last.flatMap({ UInt64($0) }) else { return nil }
        return allPages().first { $0.healthInstanceID == instance }
    }

    func repair(_ action: AppHealth.Action) async -> Bool {
        guard let page = page(forPart: action.id) else { return false }
        Self.logger.notice("health: \(action.action.rawValue, privacy: .public) \(action.id, privacy: .public) is page \(page.healthDescriptorID, privacy: .public) tab \(page.healthTabKey() ?? "none", privacy: .public)")
        guard !page.holdsEdits else { return false }
        switch action.action {
        case .reloadPage:
            return await page.reloadKeepingState()
        case .restartRenderer:
            guard !allPages().contains(where: \.holdsEdits) else { return false }
            return page.restartRenderer()
        default:
            return false
        }
    }

    private func probe(_ action: AppHealth.Action) async -> Bool {
        guard let page = page(forPart: action.id) else { return false }
        return await page.probe()
    }

    func inject(_ id: String, fault: String) async -> Bool {
        guard fault == "hang", let page = page(forPart: id) else { return false }
        return await page.injectHealthHang()
    }
}
