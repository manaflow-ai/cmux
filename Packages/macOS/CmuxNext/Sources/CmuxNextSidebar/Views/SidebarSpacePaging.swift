import AppKit
import CmuxNextDesign
import CmuxNextWakeups
import OSLog
import QuartzCore

/// R99: the sidebar's spaces are pages side by side in dot order. A
/// two-finger horizontal scroll brings the real rows of the space beside it
/// (`SidebarModel.spaceSections`) in 1:1 with the fingers, rubber-bands at the
/// ends and snaps by distance or velocity (`SpacePager`). As in Arc, both
/// pages move together at full opacity, so mid-swipe the rows of both spaces
/// show side by side (Lucas 2026-12-04: no fade). A pull past the last space
/// shows a glow and a "+" that fills (`SpaceCreateCue`); a release with it full
/// makes a new space. A switch by dot, key, wheel, palette or CLI shows the new
/// space's rows at once (Lawrence 2026-11-10: a press on a space "instantly
/// switches"), and they push a picture of the old rows out the same way
/// (`prepareSwitchSlide`): the switch is not delayed, the new rows take clicks
/// at once, and the picture is one bitmap, not a second list. Pages move by
/// layer translation only (no layout, no reload during the gesture). The pages
/// follow the fingers once a display frame, lightly smoothed (`follow`), and
/// every page move after the fingers glides on one soft critically damped
/// spring (`Glide`) that a release starts at the fingers' speed.
@MainActor final class SidebarSpacePaging {
    unowned let host: SidebarView
    var pager: SpacePager?
    var profiles: [ProfileKey] = []
    var neighbor: (index: Int, view: NSView, list: SidebarListView)?
    var samples: [(time: TimeInterval, dx: CGFloat)] = []
    /// The space a release switched to, until the model shows it.
    var pendingTarget: ProfileKey?
    /// The last page, kept off screen for the next swipe: its list keeps its row views
    /// (pool), so a page makes no new row views once warm (space-switch-fast: a new list per
    /// page built every row view, its buttons and their constraints, from scratch).
    var sparePage: SpacePageView?
    /// The old space's rows as they were drawn, while a switch that did not come from the fingers slides; nil at rest.
    var slideOut: SpacePageView?
    /// The "+" past the last space, while a pull shows it.
    var createCue: SpaceCreateCue?
    /// The rows every space shows (`SpaceStillBand`), held still while the pages move: their picture over the pages,
    /// the pages clipped below `cut` and a page beside moved so its rows land under them (`next`), in points from the
    /// list's visible top. Nil at rest.
    var still: (view: SpacePageView, cut: CGFloat, next: CGFloat, keys: Set<SidebarRowKey>)?

    /// Trackpad travel past the last space, in points, before a release makes a new space.
    /// Measured in points rather than sidebar widths so a wide sidebar does not stretch the pull
    /// off the trackpad, while still long enough that an accidental overshoot past the last space
    /// never makes one (Lawrence 2026-12-08: "to make a new space i have to scroll right on
    /// touchpad too much, i run out of space on trackpad").
    static let createPullPoints: CGFloat = 150

    /// `createPullPoints` in pages for `width`, kept inside `SpacePager.pullLimit` so a pull can
    /// always overshoot the threshold cleanly.
    static func createPull(forWidth width: CGFloat) -> CGFloat {
        min(createPullPoints / max(1, width), SpacePager.pullLimit - 0.2)
    }

    var createPull: CGFloat { Self.createPull(forWidth: width) }

    /// A page move's spring: critically damped (no motion passes its target, `SpringParameters.admitted`) and
    /// softer than the UI's move tokens, so a page glides into place (Lucas 2026-12-04: "flowing like water", not
    /// snappy). `velocity`: points per second at the start, a release's finger speed.
    struct Glide {
        var response: Double
        var velocity: CGFloat = 0
    }

    /// The release spring's response, in seconds.
    static let releaseResponse = 0.46
    /// The response of a switch by dot, key, wheel, palette or CLI, in seconds.
    static let switchResponse = 0.44
    /// The time constant the pages follow the fingers with, in seconds: trackpad events do not come on the display's
    /// beat, so a page moved per event moves by uneven steps; per frame and smoothed over about one frame it flows.
    static let followTime = 0.024
    /// The time constant of the "+" and the dots' chip after the pages: a second smoothing, so they glide on from
    /// the pages' path and never step with the fingers' events (Lucas 2026-12-05: "make this smoother").
    static let cueTime = 0.045

    /// Frames from the window's FrameScheduler while the pages catch up with the fingers.
    lazy var follower = FrameClient(owner: "Sidebar.spacePaging", view: host) { [weak self] tick in
        self?.follow(tick) ?? false
    }
    /// The offset on screen while the fingers move, in pages; `pager.offset` is where they are.
    var shown: CGFloat = 0
    /// The pull past the last space the "+" shows, in pages, following the fingers as the pages do.
    var shownPull: CGFloat = 0
    /// `shownPull` smoothed once more (`cueTime`): the pull the "+" and the dots' chip show.
    var cuePull: CGFloat = 0
    /// The dots: their chip moves with the pages (`SpaceChipShift`).
    weak var dots: ProfileBarView?
    /// A release that made no space: the "+" goes back under the edge with the band, read off the list's spring each frame.
    var cueSettles = false
    /// Bumped when the fingers take the pages: the glide they caught does not finish (its completion is stale).
    var glideID = 0
    /// A release's glide is running: only then does the page's presentation say where it shows. Right after the
    /// pages were set at rest it still has the old frame's value (a new swipe after a switch started at a band
    /// that was not there, and once made a space on its own).
    var gliding = false
    /// The old space's rows as they were drawn, leaving on the page's glide after a release's switch (`handOffTurn`).
    var turnOut: SpacePageView?
    /// When a release sent the model a space to show (a switch or a new space), until the model shows it. Only then
    /// do the pages wait: before, the fingers catch the glide where it is (Lucas 2026-12-05: "losing focus").
    var sentAt: TimeInterval?
    /// Finger velocity (pt/s) from a pull-to-create release, carried into the Create a Space slide-in.
    var createVelocity: CGFloat = 0
    /// True while a pull-to-create release is holding the band for Create a Space to take over.
    var holdingCreate = false
    /// Skips the list's own switch slide once when Create a Space is about to run its own slide-in transition.
    var suppressNextSwitchSlide = false
    /// A sent space the model has not shown after this long no longer holds the pages.
    static let sentTimeout: TimeInterval = 1.5
    /// Why a gesture did or did not take the pages (`log stream --level debug --predicate 'category == "sidebar.spaceSwipe"'`).
    static let log = Logger(subsystem: "com.cmuxterm.app.next", category: "sidebar.spaceSwipe")

    /// The host as a weak reference: an animation completion runs after the host may be gone
    /// (a window closed mid-swipe), and reading the unowned `host` then traps.
    weak var liveHost: SidebarView?

    init(host: SidebarView) {
        self.host = host
        liveHost = host
    }

    var page: NSView { host.scrollView }
    var width: CGFloat { max(1, page.frame.width) }

    // MARK: Gesture

    /// Pages from the list and the dots: a trackpad 1:1, a mouse wheel by
    /// one space a notch.
    func attach(list: SidebarScrollView, dots: ProfileBarView) {
        self.dots = dots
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

    /// Swipes page spaces and the pull past the last space makes one, also with `sidebar.showSpaces` off (the
    /// default, https://github.com/manaflow-ai/cmux/issues/48355): that setting hides the strip, not the gesture
    /// (Lucas 2026-12-07: "we shouldn't show spaces by default on sidebar ... i cant scroll horizontally to create
    /// spaces anymore").
    var pagesSpaces: Bool { true }

    /// The fingers take the pages. A glide still running (a release's settle, or a turn the live list took over
    /// at the switch) is caught where it shows, so a swipe right after another one goes on from there: before, a swipe
    /// was refused until the release's spring had fully settled and its switch arrived (about 0.6 s, longer than
    /// the motion shows), and a settle was snapped back to rest (Lucas 2026-12-05: "losing focus").
    func start() {
        endSwitchSlide() // the fingers take the list where it is going
        profiles = host.model.profiles.map(\.id)
        if let sent = sentAt {
            guard ProcessInfo.processInfo.systemUptime - sent >= Self.sentTimeout else {
                Self.log.debug("start refused: the model has not shown the sent space yet")
                return
            }
            Self.log.error("the model did not show the sent space in \(Self.sentTimeout)s: pages released")
            endPaging()
        }
        guard pagesSpaces, !profiles.isEmpty, let active = host.model.activeProfileID,
              let index = profiles.firstIndex(of: active) else {
            Self.log.debug("start refused: spaces off or no current space")
            return
        }
        let caught = gliding ? -shift(of: page) / width : 0
        gliding = false
        createVelocity = 0
        holdingCreate = false
        glideID += 1 // a caught glide's completion does nothing
        let pager = SpacePager(index: index, count: profiles.count, showing: caught)
        self.pager = pager
        samples = []
        shown = pager.offset
        shownPull = pager.index == pager.count - 1 ? max(0, pager.raw) : 0
        cuePull = shownPull
        cueSettles = false
        if shownPull == 0 { hideCreateCue() }
        host.clipsToBounds = true
        page.wantsLayer = true
        if still == nil { holdStill() } // a caught glide keeps its still rows: the page is clipped and moved now
        // A caught turn: the real page of the old space takes the place of its picture.
        showNeighbor(pager.neighbor)
        turnOut?.removeFromSuperview()
        turnOut = nil
        place(offset: shown, animated: nil) // the pages stop where the fingers caught them
        Self.log.debug("start: space \(index) of \(pager.count), caught at \(Double(pager.offset)) pages")
    }

    /// A page's shift on screen now, in points.
    func shift(of view: NSView) -> CGFloat {
        guard let layer = view.layer else { return 0 }
        return (layer.presentation() ?? layer).transform.m41 // a page's transform is its x shift only (`SpacePageLayer`)
    }

    func move(_ dx: CGFloat, _ time: TimeInterval) {
        guard var pager else { return }
        pager.drag(by: dx, width: width)
        self.pager = pager
        samples.append((time, dx))
        samples.removeAll { time - $0.time > 0.1 }
        showNeighbor(pager.neighbor)
        follower.activate()
    }

    /// One display frame of a gesture: the pages go part of the way to the fingers, by the time since the last frame.
    func follow(_ tick: FrameTick) -> Bool {
        guard liveHost != nil else { return false }
        guard let pager else { return settleCue() }
        let target = pager.offset, pull = pager.index == pager.count - 1 ? max(0, pager.raw) : 0
        let step = CGFloat(1 - exp(-tick.frameElapsed / Self.followTime))
        shown += (target - shown) * step
        if abs(target - shown) * width < 0.25 { shown = target }
        shownPull += (pull - shownPull) * step
        if abs(pull - shownPull) * width < 0.25 { shownPull = pull }
        cuePull += (shownPull - cuePull) * CGFloat(1 - exp(-tick.frameElapsed / Self.cueTime))
        if abs(shownPull - cuePull) * width < 0.25 { cuePull = shownPull }
        place(offset: shown, animated: nil)
        showCreateCue(pull: cuePull)
        if let dots { PagingChip.move(dots, to: PagingChip.shift(dots, offset: shown, fill: min(cuePull / createPull, 1))) }
        return shown != target || shownPull != pull || cuePull != pull
    }

    /// Moves the dots' chip to its place for pages at `offset` and `fill` of a pull, on `glide` with the pages: the
    /// fingers' speed scaled from the pages' travel (`from` to `offset`, in pages) to the chip's.
    func glideChip(offset: CGFloat, fill: CGFloat, from: CGFloat, _ glide: Glide) {
        guard let dots else { return }
        let to = PagingChip.shift(dots, offset: offset, fill: fill), shift = dots.pagingShift
        guard Motion.sidebar.animatesMovement(in: host.window) else { return PagingChip.move(dots, to: to) }
        let pages = (from - offset) * width
        var chip = glide
        chip.velocity = pages != 0 ? glide.velocity * (to - shift) / pages : 0
        PagingChip.move(dots, to: to) { Self.glideAnimation(chip, "position.x", from: $0, to: $1) }
    }

    func release() {
        guard let pager else { return }
        let span = (samples.last?.time ?? 0) - (samples.first?.time ?? 0)
        let velocity = span > 0 ? samples.dropFirst().reduce(0) { $0 + $1.dx } / span : 0
        let target = pager.target(velocity: velocity, width: width)
        self.pager = nil
        follower.deactivate()
        // The pages move as the fingers did: x grows as the fingers go right.
        let glide = Glide(response: Self.releaseResponse, velocity: velocity)
        let pull = pager.index == pager.count - 1 ? max(0, pager.raw) : 0
        let creates = pagesSpaces && pager.index == pager.count - 1
            && (pull >= createPull || (createCue?.isFull == true && pull > 0))
        let id = glideID
        gliding = !creates
        if creates {
            hideCreateCue()
            glideChip(offset: 0, fill: 1, from: shown, glide) // the new space's dot comes in under it
        } else if createCue != nil {
            cueSettles = true // the chip goes back with the "+" (`settleCue`)
            follower.activate()
        }
        if creates {
            // Hold the pulled band where the fingers left it until Create a Space takes over with a slide-in
            // (or `settleCreate` / `expireSent` releases it if the create is refused or fails).
            createVelocity = velocity
            holdingCreate = true
            sentAt = ProcessInfo.processInfo.systemUptime
            Self.log.debug("release: new space")
            host.model.send(.newProfile)
            expireSent()
            return
        }
        // A swipe that began before Spaces turned off settles back on its own page (no switch it would be refused).
        let goes = target != pager.index && pagesSpaces
        let end: CGFloat = goes ? (target > pager.index ? 1 : -1) : 0
        if goes { pendingTarget = profiles[target] }
        Self.log.debug("release: from space \(pager.index) at \(Double(pager.offset)) pages, \(Double(velocity)) pt/s, to space \(goes ? target : pager.index)")
        if !cueSettles { glideChip(offset: end, fill: 0, from: shown, glide) }
        place(offset: end, animated: glide) { [weak self] in
            guard let self, self.glideID == id else { return } // the fingers caught it, or the switch took the glide over
            self.gliding = false
            // A switch on its way ends the turn when the model shows it (`modelDidSwitch`).
            if self.pendingTarget != nil, self.sentAt != nil { return }
            self.endPaging()
        }
        guard goes, let target = pendingTarget else { return }
        // The switch goes now, not when the glide ends: the glide runs on the render server, so the switch's work on
        // the main thread does not stop it. Sent at the glide's end, a quick next swipe caught the glide first and ran
        // the switch as the fingers started (12 to 93 ms frozen, Lucas 2026-12-06: "quick swipes is super bad").
        // perf-gate-ok: one commit at a release, so the glide runs on the render server before the switch's main-thread work (without it the glide waited for the switch).
        CATransaction.flush()
        sentAt = ProcessInfo.processInfo.systemUptime
        host.model.send(.switchProfile(target))
        expireSent()
    }

    /// A sent space the model does not show (a window that refuses it: an incognito window's normal space) ends
    /// the paging after `sentTimeout`, so the pages, the wheel and the next swipe are not held by it. The model
    /// shows a space in the same turn as a rule (`modelDidSwitch` clears `sentAt`), so this waits on nothing then.
    func expireSent() {
        guard let sent = sentAt else { return }
        // task-owner: SidebarSpacePaging; one per release whose sent space has not shown, ends at `sentTimeout`.
        // main-hop-allow: one per such release; its main work is one compare and at most one endPaging.
        Task { @MainActor [weak self] in
            // wakeup-allow: one-shot bound on a sent space the model has not shown.
            try? await Task.sleep(for: .seconds(Self.sentTimeout))
            guard let self, self.liveHost != nil, self.sentAt == sent else { return }
            Self.log.error("the model did not show the sent space in \(Self.sentTimeout)s: pages released")
            self.endPaging()
        }
    }

    /// The model shows another space: the real list takes the page's place
    /// at once (no reload animation). The space is the one a release switched
    /// to, or a direct selection that superseded an in-flight swipe before
    /// its switch arrived; both drop the lock and the page, so later swipes
    /// and wheel paging remain available. A switch from elsewhere (a dot click) while the fingers hold the pages, or
    /// while a turn's old rows still leave, ends the paging too: its pages show the space that was.
    func modelDidSwitch() {
        let hadSent = sentAt != nil || holdingCreate
        sentAt = nil
        holdingCreate = false
        guard let target = pendingTarget else {
            if hadSent || pager != nil || neighbor != nil || turnOut != nil { endPaging() }
            return
        }
        if pager == nil, gliding, let neighbor, profiles.indices.contains(neighbor.index), profiles[neighbor.index] == target,
           host.model.activeProfileID == target {
            return handOffTurn(neighbor.view)
        }
        endPaging()
    }

    func endPaging() {
        pager = nil
        samples = []
        pendingTarget = nil
        sentAt = nil
        createVelocity = 0
        holdingCreate = false
        suppressNextSwitchSlide = false
        gliding = false
        turnOut?.removeFromSuperview()
        turnOut = nil
        if let view = neighbor?.view { retire(view) }
        neighbor = nil
        follower.deactivate()
        hideCreateCue()
        if let dots { PagingChip.move(dots, to: 0) }
        releaseStill()
        translate(page, 0, animated: nil)
        host.clipsToBounds = false
    }

    func showNeighbor(_ index: Int?) {
        guard neighbor?.index != index else { return }
        if let view = neighbor?.view { retire(view) }
        neighbor = nil
        guard let index else { return }
        let container = makePage(host.model.spaceSections?(profiles[index]) ?? [])
        // The list sits in the edge fade view: pages are its siblings there.
        (page.superview ?? host).addSubview(container, positioned: .above, relativeTo: page)
        guard let list = container.list else { return }
        list.reload(animated: false)
        if let still {
            // Its rows land under the still ones, as the list lays them out once it shows that space; any still
            // row it draws itself hides under the picture.
            let first = list.displayed.rows.sorted { $0.y < $1.y }.first { !still.keys.contains($0.key) }
            list.frame.origin.y = still.next - (first?.y ?? 0)
            Self.clip(container, below: still.cut)
        }
        neighbor = (index, container, list)
        // At its place now: at 0 for a frame, it drew over the live list.
        if let current = pager?.index {
            translate(container, ((index > current ? 1 : -1) - shown) * width, animated: nil)
        }
    }

    // MARK: Mouse wheel

    /// One mouse wheel page (`SpaceWheelPager`): the space beside shows at
    /// rest, like a switch by dot. Past the first or last space nothing moves
    /// (POLISH: no bouncy transforms).
    func page(by step: Int) {
        guard pagesSpaces, pager == nil, sentAt == nil, step != 0 else { return }
        // A glide still running (a settle, or a turn's old rows leaving) stops at rest: the wheel's switch slides
        // on its own (`prepareSwitchSlide`).
        if gliding || neighbor != nil || turnOut != nil { endPaging() }
        _ = host.model.stepProfile(by: step)
    }
}
