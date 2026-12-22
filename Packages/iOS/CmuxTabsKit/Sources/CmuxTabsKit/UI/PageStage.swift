#if os(iOS)
import QuartzCore
import SwiftUI
import UIKit

/// The zooming page on the render server.
///
/// The active tab's live pages are hosted in a UIKit view tree this owns (`PageIsland`), and every
/// part of the page that moves with the zoom (the clip and its corners, the page's scale and
/// origin inside it, the card shadow, the card's close button, the screen's edge fade) is a
/// property of a layer here. A committed flight (`ZoomFlight`) is handed to Core Animation once,
/// as key frames of the same arithmetic `placedPage` did on every frame (`PageFrameGeometry`), so
/// the display shows every frame of it whatever the main thread is doing: a chat streaming, the
/// grid waking, the Mac's updates. A finger (a pinch, a swipe up on the bar) sets the layers
/// directly on each of its events, and the settled page or card is placed from the screen's
/// state (`Placement`). SwiftUI never moves the page: it keeps the island full screen.
@MainActor
final class PageStage {
    /// Whether the page takes touches: only settled as the page, and not while a toolbar swipe,
    /// an edit or its card stand-in has it. On the grid (the active card's long press, tap and
    /// close are the grid's) and in a flight every touch goes past the stage.
    nonisolated static func takesTouches(phase: TabZoomState.Phase, swiping: Bool, editing: Bool, asCard: Bool) -> Bool {
        phase == .page && !swiping && !editing && !asCard
    }

    /// Where the screen wants the page when no flight or finger moves it.
    enum Placement: Equatable {
        /// The settled page or card.
        case settled(PageFrame)
        /// A flight or a finger owns it (`render`, `interactive`).
        case moving
    }

    let controller = PageStageController()
    /// The flight's geometry at the moment it is asked for: the screen's state now (its layout,
    /// the card the zoom aims at), read through the screen's last body. Set on every body run.
    var geometry: () -> PageFrameGeometry? = { nil }
    // (Set by `PageIsland` on every run of the screen's body.)
    /// The grid's scroll (moves the settled card).
    private weak var scroll: GridScrollTracker?
    private var placement: Placement = .settled(PageFrame.empty)
    private var flight: ZoomFlight?
    /// The geometry the running flight's frames were made with (a change of its card end
    /// re-aims the rest of the flight, `PageFlightFrames.Blend`).
    private var flightGeometry: PageFrameGeometry?
    /// The flight's frames, in the trajectory's seconds.
    private var flightFrames: PageFlightFrames?
    private var flightKeyBegin = 0.0
    private var follow: CGPoint = .zero
    private var lastFrame: PageFrame = .empty
    private var background: UIColor = .clear
    #if DEBUG
    /// Media time the running flight's first frame reached the render server (frame logs).
    private(set) var committedAt: Double?
    /// Media time the running flight stops moving on screen (`PageFlightFrames.motionEnd`), once
    /// its begin is known (frame logs: the window a screen recording is read in).
    var motionEndAt: Double? {
        guard let begin = flight?.begin ?? lastFlightBegin, let frames = lastFlightFrames else { return nil }
        return begin + frames.motionEnd()
    }
    private var lastFlightBegin: Double?
    private var lastFlightFrames: PageFlightFrames?
    #endif

    var view: PageStageView { controller.stageView }

    /// Islands showing the stage: SwiftUI can make a new island (the same controller) before it
    /// dismantles the old one, so only the last island's leaving tears the stage down, and a
    /// stage that comes back is never torn down under it.
    private var islands = 0

    func islandMade() { islands += 1 }

    func islandDismantled() {
        islands = max(0, islands - 1)
        if islands == 0 { tearDown() }
    }

    /// The last island left the screen (`PageIsland.dismantleUIViewController`): the stage lets go
    /// of everything the screen's body gave it. Shown again, it builds its pages afresh. Its pages and the geometry closure hold the screen's
    /// values, and through them its `@State` (this stage among it): kept, the screen and its
    /// source were never freed (`ClosedPageFreedTests`).
    func tearDown() {
        geometry = { nil }
        flight = nil
        flightFrames = nil
        flightGeometry = nil
        flightBlend = nil
        controller.tearDown()
    }

    // MARK: SwiftUI's side

    /// One live page of the row (the active tab's, a strip neighbour's, a page kept unseen while
    /// a card lands in its place), each in a hosting controller of its own (`PageStageController`).
    struct PageSlot {
        var id: AnyHashable
        /// Built when its host's root runs (`LazyPage`), never in the screen's body.
        var content: AnyView
        /// Its place in the row, from the active page.
        var x: CGFloat
        /// Drawn (a page kept unseen under a landing card is not).
        var shown: Bool
        /// The page that takes touches and is read by accessibility.
        var active: Bool
    }

    /// The island's pages and the screen's wish for the page, from the screen's body. A page that
    /// leaves the row leaves the window at once; one the row may bring back (`keep`: the active
    /// page's strip neighbours) is kept out of the window as it was, the rest are let go.
    func update(pages: [PageSlot], keep: Set<AnyHashable>, glyph: AnyView, background: UIColor, placement: Placement,
                scroll: GridScrollTracker, transaction: Transaction) {
        controller.setPages(pages, keep: keep, transaction: transaction)
        controller.setGlyph(glyph)
        self.background = background
        view.pageBackdrop.backgroundColor = background
        view.clipInner.backgroundColor = lastFrame.spread > 0 ? .clear : background
        if self.scroll !== scroll {
            self.scroll = scroll
            scroll.onOriginChange = { [weak self] origin in self?.gridScrolled(origin) }
        }
        let old = self.placement
        self.placement = placement
        if placement == .moving, flight != nil { regeometry() }
        guard case .settled(let frame) = placement, flight == nil, !fingerDriven else { return }
        // A flight that landed the frame before is already there; anything else moves now, on the
        // transaction's animation when it has one (the grid's reflow moving the settled card).
        let follow = frame.followsGrid ? (scroll.screenOrigin) : .zero
        if case .settled(let was) = old, was == frame, follow == self.follow { return }
        if let animation = transaction.animation, !transaction.disablesAnimations, case .settled = old {
            UIView.animate(animation) { self.apply(frame, follow: follow) }
        } else {
            apply(frame, follow: follow, removingAnimations: true)
        }
    }

    private func gridScrolled(_ origin: CGPoint) {
        // The grid scrolled under a flight (its reveal landing late): the rest aims at the card's place.
        if flight != nil { regeometry(); return }
        guard !fingerDriven, case .settled(let frame) = placement, frame.followsGrid else { return }
        withoutActions { setFollow(origin) }
    }

    // MARK: The zoom's side (`TabZoomDriver.renderer`)

    private var fingerDriven = false

    /// A finger moves the page: this frame now, with no animation.
    func interactive(_ state: TabZoomState) {
        guard let g = geometry() else { return }
        fingerDriven = true
        flight = nil
        flightFrames = nil
        apply(g.frame(progress: state.progress, offset: state.offset, headingToOverview: true), follow: .zero, removingAnimations: true)
    }

    /// A committed flight, on the render server. A flight from rest begins with the commit that
    /// carries it (the tap's own update included), so its first frame is its first moment; a
    /// flight turned mid-air or released from a finger begins at `flight.begin` (now) and is sent
    /// at once (`CATransaction.flush`), so it continues the frame on screen.
    /// Returns false when it cannot (no geometry yet): the driver's frame clock then draws it.
    @discardableResult
    func render(_ flight: ZoomFlight) -> Bool {
        guard let g = geometry() else { return false }
        fingerDriven = false
        let from = flight.begin == nil ? ZoomFlight.headStart : 0
        let frames = PageFlightFrames(trajectory: flight.trajectory, geometry: g, from: from)
        install(frames, flight: flight, geometry: g)
        return true
    }

    /// The grid moved under the running flight (a tab came or went): the rest of the flight aims
    /// at the card's new place, from the frame on screen.
    func regeometry() {
        guard let flight, let begin = flight.begin, let old = flightGeometry, let g = geometry(),
              PageStage.moved(old.card, g.card) else { return }
        let now = CACurrentMediaTime()
        let t = max(0, now - begin)
        guard t < flight.trajectory.duration else { return }
        // The card end the flight aims at now (an earlier re-aim may still be easing toward it).
        let from = flightBlend?.card(at: t, to: old.card, end: flight.trajectory.duration) ?? old.card
        let blend = PageFlightFrames.Blend(from: from, start: t)
        let frames = PageFlightFrames(trajectory: flight.trajectory, geometry: g, from: t, blend: blend)
        install(frames, flight: flight, geometry: g)
        flightBlend = blend
    }

    /// The running flight's re-aim, if the grid moved under it.
    private var flightBlend: PageFlightFrames.Blend?

    /// A card end that moved by more than half a point.
    private static func moved(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) > 0.5 || abs(a.minY - b.minY) > 0.5 || abs(a.width - b.width) > 0.5 || abs(a.height - b.height) > 0.5
    }

    /// The zoom settled (or a cut, a finger ended it). A flight cut before its last key frame (a
    /// card tapped as the grid arrives ends the zoom on arrival) stops where it is; the screen
    /// places the settled page or card in the same update (`update`).
    func end(_ state: TabZoomState) {
        let wasFlying = flight != nil
        fingerDriven = false
        flight = nil
        flightFrames = nil
        flightGeometry = nil
        guard wasFlying, state.phase == .overview || state.phase == .page, let g = geometry() else { return }
        apply(g.frame(progress: state.progress, offset: state.offset, headingToOverview: state.phase == .overview),
              follow: .zero, removingAnimations: true)
        if case .settled(let frame) = placement, frame.followsGrid == (state.phase == .overview) {
            // The screen's body already ran for this phase.
            apply(frame, follow: frame.followsGrid ? (scroll?.screenOrigin ?? .zero) : .zero, removingAnimations: true)
        }
    }

    /// The stage draws `flight` (its key frames are on the layers).
    func owns(_ flight: ZoomFlight) -> Bool { self.flight?.id == flight.id }

    /// The media time a flight from rest began on the render server (its commit), once known:
    /// the begin Core Animation gave its key frames, else when the commit that carried them ended.
    func resolvedBegin(of flight: ZoomFlight) -> Double? {
        guard self.flight?.id == flight.id else { return nil }
        if let begin = self.flight?.begin { return begin }
        let layer = view.pageView.layer
        let media: Double
        if let anim = layer.animation(forKey: Keys.transform), anim.beginTime > 0 {
            media = layer.convertTime(anim.beginTime, to: nil)
        } else if let observed = observedCommit, observed.flight == flight.id {
            media = observed.at
        } else {
            return nil
        }
        let begin = media - flightKeyBegin
        self.flight?.begin = begin
        #if DEBUG
        lastFlightBegin = begin
        #endif
        #if DEBUG
        committedAt = media
        #endif
        return begin
    }

    /// When the commit carrying a flight from rest ended (a run-loop observer after Core
    /// Animation's commit, once).
    private var observedCommit: (flight: Int, at: Double)?

    private func observeCommit(of id: Int) {
        observedCommit = nil
        // After Core Animation's commit (order 2,000,000) in this turn's before-waiting.
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, false, Int(Int32.max) - 1) { [weak self] _, _ in
            let now = CACurrentMediaTime()
            MainActor.assumeIsolated { self?.observedCommit = (id, now) }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }

    // MARK: Layers

    private enum Keys {
        static let position = "zoom.position"
        static let bounds = "zoom.bounds"
        static let radius = "zoom.radius"
        static let transform = "zoom.transform"
        static let opacity = "zoom.opacity"
        static let colors = "zoom.colors"
    }

    private func install(_ frames: PageFlightFrames, flight: ZoomFlight, geometry g: PageFrameGeometry) {
        guard let last = frames.frames.last, frames.frames.count > 1 else {
            self.flight = nil
            if let only = frames.frames.first { apply(only, follow: .zero, removingAnimations: true) }
            return
        }
        if self.flight?.id != flight.id { flightBlend = nil }
        self.flight = flight
        flightFrames = frames
        flightGeometry = g
        #if DEBUG
        lastFlightBegin = flight.begin
        lastFlightFrames = frames
        #endif
        flightKeyBegin = frames.times.first ?? 0
        let v = view
        let explicitBegin: CFTimeInterval? = flight.begin.map { v.layer.convertTime($0 + flightKeyBegin, from: nil) }
        let duration = frames.span
        let keyTimes = frames.keyTimes.map { NSNumber(value: $0) }
        func add(_ layer: CALayer, _ keyPath: String, _ key: String, _ values: [Any]) {
            let a = CAKeyframeAnimation(keyPath: keyPath)
            a.values = values
            a.keyTimes = keyTimes
            a.duration = duration
            a.calculationMode = .linear
            a.fillMode = .backwards
            a.isRemovedOnCompletion = true
            if let explicitBegin { a.beginTime = explicitBegin }
            layer.add(a, forKey: key)
        }
        let fs = frames.frames
        withoutActions {
            // The model is the last frame: what stays once the animations end.
            apply(last, follow: .zero, removingAnimations: true)
            add(v.clipOuter.layer, "position", Keys.position, fs.map { NSValue(cgPoint: $0.rect.origin) })
            add(v.clipOuter.layer, "bounds", Keys.bounds, fs.map { NSValue(cgRect: CGRect(origin: .zero, size: $0.rect.size)) })
            add(v.clipOuter.layer, "cornerRadius", Keys.radius, fs.map { NSNumber(value: Double($0.radius)) })
            add(v.clipInner.layer, "bounds", Keys.bounds, fs.map { NSValue(cgRect: CGRect(origin: .zero, size: $0.rect.size)) })
            add(v.clipInner.layer, "cornerRadius", Keys.radius, fs.map { NSNumber(value: Double($0.leadingRadius)) })
            add(v.pageView.layer, "position", Keys.position, fs.map { NSValue(cgPoint: $0.pageOrigin) })
            add(v.pageView.layer, "transform", Keys.transform, fs.map { NSValue(caTransform3D: CATransform3DMakeScale($0.scale, $0.scale, 1)) })
            add(v.shadowView.layer, "position", Keys.position, fs.map { NSValue(cgPoint: PageStageView.shadowFrame($0.rect).origin) })
            add(v.shadowView.layer, "bounds", Keys.bounds, fs.map { NSValue(cgRect: CGRect(origin: .zero, size: PageStageView.shadowFrame($0.rect).size)) })
            add(v.shadowView.layer, "opacity", Keys.opacity, fs.map { NSNumber(value: $0.shadow) })
            let close = v.closeSize
            add(v.closeView.layer, "position", Keys.position, fs.map { NSValue(cgPoint: $0.closeFrame(size: close).origin) })
            add(v.closeView.layer, "opacity", Keys.opacity, fs.map { NSNumber(value: $0.closeOpacity) })
            add(v.fade, "colors", Keys.colors, fs.map { PageStageView.fadeColors($0.fadeAlphas) })
        }
        // A turn or a release continues the frame on screen: sent now, not after this turn's
        // other work (its SwiftUI update), which the render server would otherwise show first.
        if flight.begin != nil {
            CATransaction.flush()
            #if DEBUG
            committedAt = CACurrentMediaTime()
            #endif
        } else {
            #if DEBUG
            committedAt = nil
            #endif
            observeCommit(of: flight.id)
        }
    }

    private func apply(_ f: PageFrame, follow: CGPoint, removingAnimations: Bool = false) {
        let v = view
        if removingAnimations {
            for layer in [v.clipOuter.layer, v.clipInner.layer, v.pageView.layer, v.shadowView.layer, v.closeView.layer, v.fade] {
                layer.removeAllAnimations()
            }
        }
        lastFrame = f
        let wide = f.spread > 0
        let clip = wide ? f.rect.insetBy(dx: -f.spread, dy: 0) : f.rect
        v.clipOuter.center = clip.origin
        v.clipOuter.bounds = CGRect(origin: .zero, size: clip.size)
        v.clipOuter.layer.cornerRadius = wide ? 0 : f.radius
        v.clipInner.bounds = CGRect(origin: .zero, size: clip.size)
        v.clipInner.layer.cornerRadius = wide ? 0 : f.leadingRadius
        // The clip's own fill shows where a card's content is offset up (its bottom); a row of
        // live pages is filled by each page (and the active page's backdrop), never across the
        // strip, where the neighbours' stills show through while they mount.
        v.clipInner.backgroundColor = wide ? .clear : background
        v.pageView.center = CGPoint(x: f.pageOrigin.x + (wide ? f.spread : 0), y: f.pageOrigin.y)
        v.pageView.transform = CGAffineTransform(scaleX: f.scale, y: f.scale)
        let shadow = PageStageView.shadowFrame(f.rect)
        v.shadowView.center = shadow.origin
        v.shadowView.bounds = CGRect(origin: .zero, size: shadow.size)
        v.shadowView.alpha = f.shadow
        v.closeView.center = f.closeFrame(size: v.closeSize).origin
        v.closeView.alpha = f.closeOpacity
        v.fade.colors = PageStageView.fadeColors(f.fadeAlphas)
        setFollow(follow)
    }

    private func setFollow(_ origin: CGPoint) {
        follow = origin
        view.followView.transform = CGAffineTransform(translationX: origin.x, y: origin.y)
    }

    private func withoutActions(_ body: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body()
        CATransaction.commit()
    }

    /// Where the clip is on screen now (the stage's hit area), from the model.
    var hitRect: CGRect {
        let wide = lastFrame.spread > 0
        let clip = wide ? lastFrame.rect.insetBy(dx: -lastFrame.spread, dy: 0) : lastFrame.rect
        return clip.offsetBy(dx: follow.x, dy: follow.y)
    }
}

extension PageFrame {
    static let empty = PageFrame(rect: .zero, radius: 0, leadingRadius: 0, scale: 1, pageOrigin: .zero, shadow: 0, closeInset: 0,
                                 closeOpacity: 0, fadeAlphas: [1, 1])
}

/// The island's view controller: the stage's views, a hosting controller per live page, and the
/// card's close glyph's, as its children.
@MainActor
final class PageStageController: UIViewController {
    let stageView = PageStageView()
    /// The live pages' hosts, by tab; a host out of the window (its page left the row) is kept
    /// only while its tab is in `keep`.
    private var hosts: [AnyHashable: UIHostingController<AnyView>] = [:]
    private var plan = PageHosts<AnyHashable>()
    private var glyphHost: UIHostingController<AnyView>?
    weak var stage: PageStage?

    override func loadView() { view = stageView }

    /// Tabs with a host now, in and out of the window (tests and probes).
    var hostedPageIDs: Set<AnyHashable> { Set(hosts.keys) }
    /// Tabs whose page is in the window now.
    var attachedPageIDs: Set<AnyHashable> { Set(hosts.filter { $0.value.view.superview != nil }.keys) }

    func setPages(_ pages: [PageStage.PageSlot], keep: Set<AnyHashable>, transaction: Transaction) {
        let change = plan.update(row: pages.map(\.id), keep: keep)
        for id in change.detach { if let host = hosts[id] { detach(host) } }
        for id in change.drop { hosts[id] = nil }
        let animated = transaction.animation != nil && !transaction.disablesAnimations
        var frames: [(UIView, CGFloat)] = []
        for page in pages {
            let host: UIHostingController<AnyView>
            if let existing = hosts[page.id] {
                host = existing
                if animated {
                    // The landing's dissolve (`LandingPage`) runs in the page's own update.
                    withTransaction(transaction) {
                        host.rootView = page.content
                        host.view.setNeedsLayout()
                        host.view.layoutIfNeeded()
                    }
                } else {
                    host.rootView = page.content
                }
            } else {
                host = UIHostingController(rootView: page.content)
                host.safeAreaRegions = []
                host.sizingOptions = []
                host.view.backgroundColor = .clear
                hosts[page.id] = host
            }
            if host.view.superview == nil { attach(host) }
            host.view.alpha = page.shown ? 1 : 0
            host.view.isUserInteractionEnabled = page.active
            host.view.accessibilityElementsHidden = !page.active
            frames.append((host.view, page.x))
        }
        // The row's order is the list's (the active page under a page kept unseen above it).
        for (v, _) in frames { stageView.pageView.bringSubviewToFront(v) }
        stageView.pageFrames = frames
    }

    func setGlyph(_ glyph: AnyView) {
        if let glyphHost {
            glyphHost.rootView = glyph
            return
        }
        let g = UIHostingController(rootView: glyph)
        g.safeAreaRegions = []
        g.view.backgroundColor = .clear
        g.view.isUserInteractionEnabled = false
        // A picture of the button riding the zoom: the settled grid's button is the one to find.
        g.view.accessibilityElementsHidden = true
        addChild(g)
        stageView.closeView.addSubview(g.view)
        g.didMove(toParent: self)
        glyphHost = g
        stageView.hostedGlyph = g.view
    }

    /// Every page and the glyph let go (`PageStage.tearDown`).
    func tearDown() {
        for host in hosts.values where host.parent != nil { detach(host) }
        hosts = [:]
        plan = PageHosts<AnyHashable>()
        if let g = glyphHost {
            g.willMove(toParent: nil)
            g.view.removeFromSuperview()
            g.removeFromParent()
        }
        glyphHost = nil
        stageView.hostedGlyph = nil
        stageView.pageFrames = []
    }

    private func attach(_ host: UIHostingController<AnyView>) {
        addChild(host)
        stageView.pageView.addSubview(host.view)
        host.didMove(toParent: self)
    }

    /// Out of the window: nothing of the page lays out, draws or is committed while it is away.
    private func detach(_ host: UIHostingController<AnyView>) {
        host.willMove(toParent: nil)
        host.view.removeFromSuperview()
        host.removeFromParent()
    }
}

/// A page's content, built when the page's host runs its root and not where the slot is made: what
/// the content reads (the source's values a page or its context read) is the page's dependency,
/// and never the screen's body's, as it was when each page was a `ForEach` element.
struct LazyPage<Content: View>: View {
    let make: @MainActor () -> Content
    var body: some View { make() }
}

/// The stage's views: the fade mask over everything, the grid-follow translation, the card shadow,
/// the two clips (trailing and leading corners), the scaled page, and the close glyph.
@MainActor
final class PageStageView: UIView {
    /// The grid-follow translation. The stage's size (an empty view's subviews are left out of the
    /// accessibility tree: the page could not be read or found), and it takes any point and lets
    /// its subviews (the clip) decide; the stage's `hitTest` already limits touches to the clip.
    let followView = FollowView()
    let shadowView = UIView()
    let clipOuter = UIView()
    let clipInner = UIView()
    let pageView = UIView()
    let closeView = UIView()
    let fade = CAGradientLayer()
    var closeSize: CGFloat = 30 { didSet { setNeedsLayout() } }
    var pageSize: CGSize = .zero { didSet { if pageSize != oldValue { setNeedsLayout() } } }
    /// The live pages' views and their places in the row (`PageStageController.setPages`).
    var pageFrames: [(UIView, CGFloat)] = [] { didSet { setNeedsLayout() } }
    /// The active page's fill, under the row (the page background the pages draw on).
    let pageBackdrop = UIView()
    var hostedGlyph: UIView? { didSet { setNeedsLayout() } }
    var fadeLocations: [CGFloat] = [0, 1] { didSet { fade.locations = fadeLocations.map { NSNumber(value: Double($0)) } } }
    var shadowRadius: CGFloat = -1
    /// Where touches land: the clip on screen (else the grid under the island takes them).
    var hitRect: () -> CGRect = { .zero }
    /// Whether the page takes touches at all (`PageStage.takesTouches`): only the settled page
    /// does. On the grid, and in a flight, the stage is a picture and every touch is the grid's,
    /// whatever the SwiftUI layer around the island says.
    var takesTouches = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        for v in [followView, shadowView, clipOuter, clipInner, pageView, closeView] {
            v.layer.anchorPoint = .zero
            v.autoresizingMask = []
        }
        addSubview(followView)
        followView.frame = .zero
        followView.addSubview(shadowView)
        followView.addSubview(clipOuter)
        clipOuter.addSubview(clipInner)
        clipInner.addSubview(pageView)
        pageView.addSubview(pageBackdrop)
        pageBackdrop.isUserInteractionEnabled = false
        followView.addSubview(closeView)
        clipOuter.clipsToBounds = true
        clipInner.clipsToBounds = true
        clipOuter.layer.cornerCurve = .continuous
        clipInner.layer.cornerCurve = .continuous
        // Trailing corners on the outer clip, leading on the inner: two radii (`PageClip`).
        clipOuter.layer.maskedCorners = [.layerMaxXMinYCorner, .layerMaxXMaxYCorner]
        clipInner.layer.maskedCorners = [.layerMinXMinYCorner, .layerMinXMaxYCorner]
        shadowView.isUserInteractionEnabled = false
        closeView.isUserInteractionEnabled = false
        fade.startPoint = CGPoint(x: 0.5, y: 0)
        fade.endPoint = CGPoint(x: 0.5, y: 1)
        layer.mask = fade
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fade.frame = bounds
        CATransaction.commit()
        followView.bounds = CGRect(origin: .zero, size: bounds.size)
        let size = pageSize == .zero ? bounds.size : pageSize
        pageView.bounds = CGRect(origin: .zero, size: size)
        pageBackdrop.frame = CGRect(origin: .zero, size: size)
        for (v, x) in pageFrames {
            v.frame = CGRect(x: x, y: 0, width: size.width, height: size.height)
        }
        closeView.bounds = CGRect(x: 0, y: 0, width: closeSize, height: closeSize)
        hostedGlyph?.frame = CGRect(x: 0, y: 0, width: closeSize, height: closeSize)
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard takesTouches, hitRect().contains(point) else { return nil }
        return super.hitTest(point, with: event)
    }

    final class FollowView: UIView {
        override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { true }
    }

    /// The card shadow image's frame for the clip `rect` (`CardShadow`: blur margin, 3 pt down).
    static func shadowFrame(_ rect: CGRect) -> CGRect {
        rect.insetBy(dx: -CardShadow.margin, dy: -CardShadow.margin).offsetBy(dx: 0, dy: CardShadow.y)
    }

    /// The shadow image for the cards' corner (`CardShadow.image`), stretched between its caps.
    func setShadow(radius: CGFloat, scale: CGFloat) {
        guard radius != shadowRadius else { return }
        shadowRadius = radius
        let (image, cap) = CardShadow.image(radius: radius, scale: scale)
        shadowView.layer.contents = image.cgImage
        shadowView.layer.contentsScale = image.scale
        let w = image.size.width, h = image.size.height
        shadowView.layer.contentsCenter = CGRect(x: cap / w, y: cap / h, width: max(0, (w - 2 * cap) / w), height: max(0, (h - 2 * cap) / h))
    }

    static func fadeColors(_ alphas: [CGFloat]) -> [CGColor] {
        alphas.map { UIColor(white: 0, alpha: $0).cgColor }
    }
}

/// The active tab's live pages in the page stage (`PageStage`): full screen in SwiftUI's layout,
/// placed and moved inside by the stage.
struct PageIsland: UIViewControllerRepresentable {
    let stage: PageStage
    let placement: PageStage.Placement
    let pages: [PageStage.PageSlot]
    /// Tabs whose page may come back to the row (`PageStage.update`).
    let keep: Set<AnyHashable>
    let glyph: AnyView
    let background: Color
    let size: CGSize
    let closeSize: CGFloat
    let cardRadius: CGFloat
    let fadeLocations: [CGFloat]
    let scroll: GridScrollTracker
    /// Whether the page takes touches now (`PageStage.takesTouches`).
    let takesTouches: Bool
    /// The flight geometry at the moment the stage asks (`PageStage.geometry`).
    let geometry: () -> PageFrameGeometry

    func makeUIViewController(context: Context) -> PageStageController {
        let c = stage.controller
        c.stage = stage
        stage.islandMade()
        c.stageView.hitRect = { [weak stage] in stage?.hitRect ?? .zero }
        return c
    }

    func updateUIViewController(_ controller: PageStageController, context: Context) {
        let env = context.environment
        let v = controller.stageView
        stage.geometry = geometry
        v.takesTouches = takesTouches
        v.pageSize = size
        v.closeSize = closeSize
        if v.fadeLocations != fadeLocations { v.fadeLocations = fadeLocations }
        v.setShadow(radius: cardRadius, scale: env.displayScale)
        let traits = UITraitCollection(userInterfaceStyle: env.colorScheme == .dark ? .dark : .light)
        let pages = pages.map { page in
            var p = page
            p.content = AnyView(page.content.environment(\.self, env))
            return p
        }
        stage.update(pages: pages, keep: keep, glyph: AnyView(glyph.environment(\.self, env)),
                     background: UIColor(background).resolvedColor(with: traits), placement: placement, scroll: scroll,
                     transaction: context.transaction)
    }

    static func dismantleUIViewController(_ controller: PageStageController, coordinator: ()) {
        if let stage = controller.stage { stage.islandDismantled() } else { controller.tearDown() }
    }
}
#endif
