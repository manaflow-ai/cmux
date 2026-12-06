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
@MainActor final class SidebarSpacePaging {
    private unowned let host: SidebarView
    private var pager: SpacePager?
    private var profiles: [ProfileKey] = []
    private(set) var neighbor: (index: Int, view: NSView, list: SidebarListView)?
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
    /// True while the current horizontal trackpad gesture is driving the sidebar drawer 1:1.
    private var draggingDrawer = false

    /// The host as a weak reference: an animation completion runs after the host may be gone
    /// (a window closed mid-swipe), and reading the unowned `host` then traps.
    private weak var liveHost: SidebarView?

    init(host: SidebarView) {
        self.host = host
        liveHost = host
    }

    private var page: NSView { host.scrollView }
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
        if draggingDrawer {
            let forward: ProfileSwipeTracker.Phase = phase == .momentum ? .ended : phase
            host.drawerChrome.onHorizontalScroll?(forward, deltaX, time)
            if phase == .ended || phase == .momentum { draggingDrawer = false }
            return
        }
        switch phase {
        case .began:
            if shouldRouteToDrawer(deltaX: deltaX) {
                draggingDrawer = true
                host.drawerChrome.onHorizontalScroll?(.began, deltaX, time)
                return
            }
            start()
            move(deltaX, time)
        case .changed:
            if pager == nil, shouldRouteToDrawer(deltaX: deltaX) {
                draggingDrawer = true
                host.drawerChrome.onHorizontalScroll?(.began, deltaX, time)
                return
            }
            if pager == nil { start() }
            move(deltaX, time)
        case .ended:
            release()
        case .momentum:
            break
        }
    }

    /// Routes a horizontal swipe to the left sidebar drawer when space paging does not claim it:
    /// whenever Spaces are off (the default), there is at most one space, or the user swipes past
    /// the leading edge of the first space.
    private func shouldRouteToDrawer(deltaX: CGFloat) -> Bool {
        guard host.drawerChrome.onHorizontalScroll != nil, !host.model.isHidden, host.model.style != .rail else { return false }
        let openingDelta = host.design.sidebarSide == .right ? -deltaX : deltaX
        guard openingDelta > 0 else { return false }
        guard pagesSpaces else { return true }
        let list = host.model.profiles.map(\.id)
        guard list.count > 1, let active = host.model.activeProfileID, let idx = list.firstIndex(of: active) else {
            return true
        }
        return idx == 0
    }

    /// `sidebar.showSpaces` off (the default, https://github.com/manaflow-ai/cmux/issues/48355): no swipe or
    /// wheel pages to another space, so the list stays on the space the window shows.
    private var pagesSpaces: Bool { host.design.sidebarSections.showSpaces }

    private func start() {
        guard pagesSpaces else { return }
        commitPendingTarget()
        profiles = host.model.profiles.map(\.id)
        guard profiles.count > 1, let active = host.model.activeProfileID,
              let index = profiles.firstIndex(of: active) else { return }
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
        pager = SpacePager(index: index, count: profiles.count, offset: -currentX / width)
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
        let target = pager.target(velocity: velocity, width: width)
        self.pager = nil
        // A swipe that began before Spaces turned off settles back on its own page (no switch it would be refused).
        let goes = target != pager.index && pagesSpaces
        let end: CGFloat = goes ? (target > pager.index ? 1 : -1) : 0
        if goes {
            pendingTarget = profiles[target]
            pendingTargetSent = false
        }
        place(offset: end, animated: .settle) { [weak self] in
            guard let self else { return }
            if goes, self.pagesSpaces, let target = self.pendingTarget {
                self.pendingTargetSent = true
                self.host.model.send(.switchProfile(target))
            } else {
                self.endPaging()
            }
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
        if let view = neighbor?.view { retire(view) }
        neighbor = nil
        translate(page, 0, animated: nil)
        host.clipsToBounds = false
    }

    private func showNeighbor(_ index: Int?) {
        guard neighbor?.index != index else { return }
        if let view = neighbor?.view { retire(view) }
        neighbor = nil
        guard let index else { return }
        let container = makePage(host.model.spaceSections?(profiles[index]) ?? [])
        // The list sits in the edge fade view: pages are its siblings there.
        (page.superview ?? host).addSubview(container, positioned: .above, relativeTo: page)
        guard let list = container.list else { return }
        list.reload(animated: false)
        neighbor = (index, container, list)
    }

    private func place(offset: CGFloat, animated spring: MotionSpring?, completion: (() -> Void)? = nil) {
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
        translate(page, -offset * width, animated: spring)
        if let neighbor, let current = pager?.index ?? profiles.firstIndex(where: { $0 == host.model.activeProfileID }) {
            let side: CGFloat = neighbor.index > current ? 1 : -1
            translate(neighbor.view, (side - offset) * width, animated: spring)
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
    private func translate(_ view: NSView, _ x: CGFloat, animated spring: MotionSpring?) {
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

/// A swipe's page: drawn only, never hit (the gesture and clicks stay on
/// the list).
final class SpacePageView: NSView {
    var list: SidebarListView?
    nonisolated override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func makeBackingLayer() -> CALayer { SpacePageLayer() }
}

/// A page's backing layer: it moves by `shiftX` only. AppKit writes a view's
/// geometry to its layer on the first display pass after the view is
/// inserted, transform included (identity), so a page placed at a swipe's
/// first event went back to 0 in the layer's value (cx-gq1k; the hold
/// animation only kept what the render server shows, and a host without a
/// screen shows nothing). Every transform written here is the page's shift.
nonisolated final class SpacePageLayer: CALayer {
    var shiftX: CGFloat = 0 {
        didSet { super.transform = CATransform3DMakeTranslation(shiftX, 0, 0) }
    }

    override init() { super.init() }

    override init(layer: Any) {
        super.init(layer: layer)
        shiftX = (layer as? SpacePageLayer)?.shiftX ?? 0
    }

    required init?(coder: NSCoder) { super.init(coder: coder) }

    override var transform: CATransform3D {
        get { super.transform }
        set { super.transform = CATransform3DMakeTranslation(shiftX, 0, 0) }
    }

    override func setAffineTransform(_ transform: CGAffineTransform) {
        super.transform = CATransform3DMakeTranslation(shiftX, 0, 0)
    }
}
