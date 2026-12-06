import AppKit
import CmuxNextDesign
import QuartzCore

/// R99: the sidebar's spaces are pages side by side in dot order. A
/// two-finger horizontal scroll moves the workspace list 1:1 with the
/// fingers with the real rows of the space beside it (`SidebarModel
/// .spaceSections`), rubber-bands at the ends and snaps by distance or
/// velocity (`SpacePager`). Only the fingers move pages: a switch by dot,
/// key, wheel, palette or CLI shows the new space's rows at rest in its own
/// frame, as a browser shows a tab (Lawrence 2026-11-10: a press on a space
/// "instantly switches"; the old page slid out for 0.2 s and cost a second
/// list per switch). Pages move by layer translation only (no layout, no
/// reload during the gesture).
///
/// The Priority page is the page before the first space (`SidebarPriorityPage`): the same swipe shows
/// it and leaves it, and it is the one page that stays when the fingers lift (`showsPriorityPage`).
@MainActor final class SidebarSpacePaging {
    /// One page of the row a swipe moves through: the Priority page (always first), the live list whatever
    /// space it shows (the one page beside the Priority page while that shows), or a space's rows.
    enum Page: Equatable { case priority, list, space(ProfileKey) }

    private unowned let host: SidebarView
    private var pager: SpacePager?
    /// The pages of the swipe or settle under way, and which of them was at rest when it began.
    private var pages: [Page] = []
    private var current = 0
    /// The page beside the current one while it shows: a space's rows (`list`), or a live page (the Priority page,
    /// or the list on the way back from it).
    private(set) var neighbor: (index: Int, view: NSView, list: SidebarListView?)?
    let priorityPage = SidebarPriorityPage()
    /// The Priority page is the page at rest, in the list's place.
    private(set) var showsPriorityPage = false
    /// Where a settle between the Priority page and the list is headed (true: the Priority page); nil at rest
    /// and under the fingers.
    private var heading: Bool?
    private var samples: [(time: TimeInterval, dx: CGFloat)] = []
    /// The space a release switched to, until the model shows it.
    private(set) var pendingTarget: ProfileKey?
    /// Whether `pendingTarget`'s `.switchProfile` intent was already sent by a finished settle.
    private var pendingTargetSent = false
    /// Bumped whenever a drag or settle begins, updates, or ends so stale completions do nothing.
    private var generation = 0
    /// The last page, kept off screen for the next swipe: its list keeps its row views
    /// (pool), so a page makes no new row views once warm (space-switch-fast: a new list per
    /// page built every row view, its buttons and their constraints, from scratch).
    private var sparePage: SpacePageView?

    /// The host as a weak reference: an animation completion runs after the host may be gone
    /// (a window closed mid-swipe), and reading the unowned `host` then traps.
    private weak var liveHost: SidebarView?

    init(host: SidebarView) {
        self.host = host
        liveHost = host
    }

    /// The page at rest.
    private var page: NSView { showsPriorityPage ? priorityPage.content?.view ?? host.scrollView : host.scrollView }
    private var width: CGFloat { max(1, page.frame.width) }

    // MARK: Gesture

    /// Pages from the list and the dots: a trackpad 1:1, a mouse wheel by
    /// one space a notch.
    func attach(list: SidebarScrollView, dots: ProfileBarView) {
        list.onHorizontalScroll = { [weak self] phase, dx, time in self?.scroll(phase, deltaX: dx, time: time) }
        dots.onHorizontalScroll = { [weak self] phase, dx, time in self?.scroll(phase, deltaX: dx, time: time) }
        list.onWheelPage = { [weak self] step in self?.page(by: step) }
        dots.onWheelPage = { [weak self] step in self?.page(by: step) }
    }

    /// One horizontal scroll event over the list (`SidebarScrollView`).
    func scroll(_ phase: ProfileSwipeTracker.Phase, deltaX: CGFloat, time: TimeInterval) {
        switch phase {
        case .began:
            start()
            move(deltaX, time)
        case .changed:
            if pager == nil { start() }
            move(deltaX, time)
        case .ended:
            release()
        case .momentum:
            break
        }
    }

    /// `sidebar.showSpaces` off (the default, https://github.com/manaflow-ai/cmux/issues/48355): no swipe or
    /// wheel pages to another space, so the list stays on the space the window shows.
    private var pagesSpaces: Bool { host.design.sidebarSections.showSpaces }

    private func start() {
        commitPendingTarget()
        // Fingers that catch a settle to or from the Priority page keep its two pages; any other swipe reads the
        // pages again (the spaces may have changed).
        let caught = neighbor.map { pages[$0.index] == .priority || pages[$0.index] == .list } ?? false
        if !caught {
            let spaces = pagesSpaces ? host.model.profiles.map(\.id) : []
            if showsPriorityPage {
                (pages, current) = ([.priority, .list], 0)
            } else if spaces.count > 1, let active = host.model.activeProfileID, let index = spaces.firstIndex(of: active) {
                (pages, current) = ([.priority] + spaces.map(Page.space), index + 1)
            } else {
                (pages, current) = ([.priority, .list], 1)
            }
            // Edit mode's bar lies over the list: no page comes in over it.
            if host.isEditingItems, !showsPriorityPage {
                pages.removeFirst()
                current -= 1
            }
        }
        guard pages.count > 1 else { return }
        generation &+= 1
        let currentX: CGFloat
        if let layer = page.layer, let anim = layer.animation(forKey: Self.translationKey) {
            let value = layer.presentation() != nil
                ? Motion.presentationValue(layer, "transform.translation.x")
                : ((anim as? CABasicAnimation)?.fromValue ?? Motion.presentationValue(layer, "transform.translation.x"))
            currentX = (value as? NSNumber).map { CGFloat($0.doubleValue) } ?? 0
        } else {
            currentX = 0
        }
        pager = SpacePager(index: current, count: pages.count, offset: -currentX / width)
        heading = nil
        samples = []
        host.clipsToBounds = true
        page.wantsLayer = true
    }

    private func move(_ dx: CGFloat, _ time: TimeInterval) {
        guard var pager else { return }
        pager.drag(by: dx, width: width)
        self.pager = pager
        samples.append((time, dx))
        samples.removeAll { time - $0.time > 0.1 }
        showNeighbor(pager.neighbor)
        place(offset: pager.offset, animated: nil)
    }

    private func release() {
        guard let pager else { return }
        generation &+= 1
        let span = (samples.last?.time ?? 0) - (samples.first?.time ?? 0)
        let velocity = span > 0 ? samples.dropFirst().reduce(0) { $0 + $1.dx } / span : 0
        var target = pager.target(velocity: velocity, width: width)
        // A swipe that began before Spaces turned off settles back on its own page (no switch it would be refused).
        if case .space = pages[target], !pagesSpaces { target = pager.index }
        self.pager = nil
        let goes = target != pager.index
        let end: CGFloat = goes ? (target > pager.index ? 1 : -1) : 0
        let landing = pages[target]
        if landing == .priority || landing == .list {
            // The pages keep the fingers' speed into the settle, so a flick does not stop and start again.
            return settle(onPriority: landing == .priority, velocity: velocity)
        }
        if goes, case .space(let space) = landing {
            pendingTarget = space
            pendingTargetSent = false
        }
        place(offset: end, animated: .settle, velocity: velocity) { [weak self] in
            guard let self else { return }
            if goes, self.pagesSpaces, let target = self.pendingTarget {
                self.pendingTargetSent = true
                self.host.model.send(.switchProfile(target))
            } else {
                self.endPaging()
            }
        }
    }

    // MARK: Priority page

    /// The footer button: to the Priority page, or back to the list. A press while the pages still settle turns
    /// them around from where they are.
    func togglePriorityPage() { showPriorityPage(!(heading ?? showsPriorityPage)) }

    /// Shows the Priority page in the list's place, or the list again, without the fingers. The pages slide as a
    /// swipe's settle does, so the button shows where the page lives; with motion off the page changes at once.
    func showPriorityPage(_ shown: Bool) {
        guard pager == nil, shown != (heading ?? showsPriorityPage) else { return }
        if heading == nil {
            commitPendingTarget()
            endPaging()
            (pages, current) = ([.priority, .list], showsPriorityPage ? 0 : 1)
            host.clipsToBounds = true
            showNeighbor(shown ? 0 : 1)
            place(offset: 0, animated: nil)
        }
        settle(onPriority: shown)
    }

    /// Springs the two live pages to rest with the Priority page (or the list) in the list's frame.
    private func settle(onPriority shown: Bool, velocity: CGFloat = 0) {
        heading = shown
        let stays = shown == showsPriorityPage
        place(offset: stays ? 0 : (shown ? -1 : 1), animated: .settle, velocity: velocity) { [weak self] in
            guard let self else { return }
            let changed = self.showsPriorityPage != shown
            self.showsPriorityPage = shown
            self.endPaging()
            if changed { self.host.priorityPageDidChange() }
        }
    }

    /// Commits and retires a settling swipe's target before starting new user paging input.
    @discardableResult
    private func commitPendingTarget() -> ProfileKey? {
        guard let pending = pendingTarget else { return nil }
        let alreadySent = pendingTargetSent
        endPaging()
        guard host.model.profiles.contains(where: { $0.id == pending }) else { return nil }
        if !alreadySent, pagesSpaces, host.model.activeProfileID != pending {
            host.model.send(.switchProfile(pending))
        }
        return pending
    }

    /// The model shows another space: the real list takes the page's place
    /// at once (no reload animation). The space is the one a release switched
    /// to, or a direct selection that superseded an in-flight swipe before
    /// its switch arrived; both drop the lock and the page, so later swipes
    /// and wheel paging remain available.
    func modelDidSwitch() {
        guard pendingTarget != nil || neighbor != nil || pager != nil else { return }
        endPaging()
    }

    private func endPaging() {
        generation &+= 1
        pager = nil
        pendingTarget = nil
        pendingTargetSent = false
        heading = nil
        if let view = neighbor?.view as? SpacePageView { retire(view) }
        neighbor = nil
        // The two live pages at rest: the shown one in its frame, the other out of sight and out of the hit test.
        translate(host.scrollView, 0, animated: nil)
        SidebarHiddenState.apply(showsPriorityPage, to: host.scrollView)
        if let view = priorityPage.content?.view {
            translate(view, 0, animated: nil)
            SidebarHiddenState.apply(!showsPriorityPage, to: view)
        }
        host.clipsToBounds = false
    }

    private func showNeighbor(_ index: Int?) {
        guard neighbor?.index != index else { return }
        if let view = neighbor?.view as? SpacePageView {
            retire(view)
        } else if let view = neighbor?.view {
            // A live page the fingers turned away from: back out of sight.
            translate(view, 0, animated: nil)
            view.isHidden = true
        }
        neighbor = nil
        guard let index else { return }
        switch pages[index] {
        case .priority:
            neighbor = (index, priorityPage.mount(beside: page, paging: self), nil)
        case .list:
            host.scrollView.isHidden = false
            neighbor = (index, host.scrollView, nil)
        case .space(let space):
            let container = makePage(host.model.spaceSections?(space) ?? [])
            // The list sits in the edge fade view: pages are its siblings there.
            (page.superview ?? host).addSubview(container, positioned: .above, relativeTo: page)
            guard let list = container.list else { return }
            list.reload(animated: false)
            neighbor = (index, container, list)
        }
    }

    /// Puts the pages at `offset`. `spring` settles them there from where they are, starting at `velocity` (the
    /// fingers', in points a second).
    private func place(offset: CGFloat, animated spring: MotionSpring?, velocity: CGFloat = 0, completion: (() -> Void)? = nil) {
        generation &+= 1
        let gen = generation
        CATransaction.begin()
        if let completion {
            CATransaction.setCompletionBlock { [weak self] in // main-proof: CATransaction.h: the completion block is called on the main thread
                MainActor.assumeIsolated {
                    guard let self, self.liveHost != nil, self.generation == gen else { return }
                    completion()
                }
            }
        }
        translate(page, -offset * width, animated: spring, velocity: velocity)
        if let neighbor {
            let side: CGFloat = neighbor.index > current ? 1 : -1
            translate(neighbor.view, (side - offset) * width, animated: spring, velocity: velocity)
        }
        CATransaction.commit()
    }

    private static let translationKey = "spacePaging.translation"

    /// Moves a page to `x`, with `spring` from its current on-screen offset.
    /// The spring holds its end value until the page moves
    /// again or goes away (cx-5k3r, "spaces animation is jank"): AppKit may
    /// reset a view-backed layer's model transform during a layout pass, so
    /// a finished settle would otherwise show the page back at 0 for the
    /// frames before its completion removes it (the old rows drawn over the
    /// new list). A move without a spring holds its value the same way
    /// (cx-gq1k): AppKit's geometry pass for a page just inserted at a
    /// swipe's first event reset its transform, so the next space's rows drew
    /// at 0 over the live list until the next event. At 0 nothing is held.
    private func translate(_ view: NSView, _ x: CGFloat, animated spring: MotionSpring?, velocity: CGFloat = 0) {
        guard let layer = view.layer else { return }
        let keyPath = "transform.translation.x"
        let start = ((layer.presentation() ?? layer).value(forKeyPath: keyPath) as? NSNumber).map { CGFloat($0.doubleValue) } ?? 0
        layer.removeAnimation(forKey: Self.translationKey)
        Motion.sidebar.transaction(nil) {
            // A page's layer keeps its shift through AppKit's geometry writes.
            (layer as? SpacePageLayer)?.shiftX = x
            layer.setValue(x, forKeyPath: keyPath)
        }
        guard let spring, Motion.sidebar.animatesMovement(in: view.window), start != x else {
            if x != 0 { layer.add(Motion.hold(keyPath, at: x), forKey: Self.translationKey) }
            return
        }
        let animation = Motion.sidebar.springAnimation(spring, keyPath, from: start, to: x)
        // Core Animation counts the start speed in whole travels a second. The spring takes as much of the
        // fingers' speed as cannot carry the page past its place (no bounce).
        animation.initialVelocity = Motion.sidebar.spring(spring).admitted(velocity: velocity, distance: x - start) / (x - start)
        animation.fillMode = .forwards
        animation.isRemovedOnCompletion = false
        layer.add(animation, forKey: Self.translationKey)
    }

    // MARK: Mouse wheel

    /// One mouse wheel page (`SpaceWheelPager`): the space beside shows at
    /// rest, like a switch by dot. Past the first or last space nothing moves
    /// (POLISH: no bouncy transforms).
    func page(by step: Int) {
        guard pagesSpaces, pager == nil, step != 0 else { return }
        if let pending = pendingTarget {
            let alreadySent = pendingTargetSent
            let order = host.model.profiles.map(\.id)
            endPaging()
            if order.contains(pending) {
                if let next = ProfileBarLogic.step(from: pending, by: step, in: order) {
                    if alreadySent || next != host.model.activeProfileID { host.model.send(.switchProfile(next)) }
                } else if !alreadySent, host.model.activeProfileID != pending {
                    host.model.send(.switchProfile(pending))
                }
                return
            }
        }
        if host.model.stepProfile(by: step), neighbor != nil {
            endPaging()
        }
    }

    // MARK: Pages

    /// A page of `sections` from their first row: it makes views for the rows in the page's
    /// frame only (`SidebarListView.pageViewport`), so a swipe costs the rows on screen, never
    /// every workspace of the space (space-switch-fast).
    private func makePage(_ sections: [SidebarSection]) -> SpacePageView {
        let container = sparePage ?? SpacePageView(frame: page.frame)
        sparePage = nil
        let list = container.list ?? SidebarListView(model: SidebarModel())
        let model = list.model
        model.sections = sections
        model.collapsedSections = Set(sections.filter(\.isCollapsed).map(\.id)) // as `SidebarModel(sections:)` sets them
        (model.workspaceRow, model.rowBadgeStyle) = (host.model.workspaceRow, host.model.rowBadgeStyle)
        model.expanded = host.model.expanded
        model.detailedStatus = host.model.detailedStatus
        (model.showsTimestamps, model.relativeTimestamps) = (host.model.showsTimestamps, host.model.relativeTimestamps)
        model.settlesFinished = host.model.settlesFinished
        (model.showsColors, model.colorIndicator) = (host.model.showsColors, host.model.colorIndicator)
        model.showsLocalMachine = host.model.showsLocalMachine
        model.groupHeaderDetails = host.model.groupHeaderDetails
        model.activeWorkspaceID = host.model.activeWorkspaceID
        model.itemFavicon = host.model.itemFavicon // link rows draw the favicons the live list draws
        container.frame = page.frame
        container.wantsLayer = true
        container.layer?.masksToBounds = true
        list.frame = container.bounds
        list.pageViewport = container.bounds
        list.autoresizingMask = [.width]
        if list.superview !== container { container.addSubview(list) }
        container.list = list
        return container
    }

    /// A page leaves the screen and waits as the spare, at rest (no shift).
    private func retire(_ view: NSView) {
        view.removeFromSuperview()
        guard let page = view as? SpacePageView else { return }
        if let layer = page.layer {
            layer.removeAllAnimations()
            Motion.sidebar.transaction(nil) { (layer as? SpacePageLayer)?.shiftX = 0 }
        }
        sparePage = page
    }
}
