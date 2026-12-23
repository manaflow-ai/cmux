import AppKit
#if DEBUG || CMUX_BENCH_HOOKS
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import CmuxNextDesign
import CmuxNextDesignTokens
import CmuxNextWakeups
import ObjectiveC
import os

/// The debug switch beside the React pane (``AgentPaneMetalSwitch``: `CMUX_METAL_TRANSCRIPT=1`, the `metal-transcript`
/// DEBUG build by default, or `debug.metal_transcript` `live`): an agent
/// chat pane keeps the React page, composer included, on its left half and draws the same chat's records in a
/// ``MetalTranscriptNSView`` on its right half, fed by the frames the page gets (``AgentPaneMetalFeed``).
///
/// Each pane holds its own side (an associated object): on from the launch switch, or as `live` set it on the panes
/// in the app's windows then.
@MainActor
final class AgentPaneMetalSide {
    private static var key: UInt8 = 0

    let view: MetalTranscriptNSView
    let presenter: MacAgentPanePresenter
    /// This pane's switch: its view shows and its feed reads frames while it is on.
    var on = AgentPaneMetalSwitch.atLaunch
    /// The page has a look only it draws: its transcript shows and not this view, though the switch is on (``wear(_:look:)``).
    var yields = false
    /// Where it reads its layout and its rows' source (tests give their own, before the first layout).
    var picks = AgentPaneMetalPicks()
    /// Metal only, for this pane.
    var solo = AgentPaneMetalSolo()
    /// The reply streaming into its chat (`inject` with `stream`).
    var stream: AgentPaneMetalStream?
    private(set) var feed: AgentPaneMetalFeed?
    /// The page's own rows, which draw over the records path's once there are any (``AgentPaneMetalRowSource``).
    private(set) lazy var rows = AgentPaneMetalPageRows(side: self)
    /// The newest seq the view has drawn (an injected record goes after it).
    var newestSeq = 0
    /// The chat whose kept records seeded the view (``seed(_:)``).
    private(set) var seeded: String?
    /// Images already decoded into the view: a rebuild hands every image again, and these are not decoded twice.
    var imagesSet: Set<String> = []
    /// When the pane's window was first seen on screen, and whether the first frame with content was logged.
    private var windowShown: Date?
    private var loggedFirstContent = false
    /// Where the reader left the chat (the place React restores, ``AgentPaneScrollAnchors``), until its row is drawn.
    private(set) var place: AgentPaneScrollAnchor?
    /// From a chat's seed (a launch or a chat switch) until its place is decided the view is covered in the page's
    /// colour: it shows nothing rather than the last chat's rows or a wrong place (verify 9fd0e4ac cold2: white, then
    /// one place, then another 6 s later; blank frames on chat switches). Uncovered once: at the kept row, at the
    /// anchor's record, at the bottom when there is no kept place, or at the bottom when the row never came
    /// (``placeWait``).
    let cover: AgentPaneMetalCover
    /// The chat whose items the view holds is not the seeded one yet (its reset is pending): no place is looked up in
    /// the last chat's rows, whose ids (`u12`) another chat reuses.
    var awaitingReset = false
    /// How the place was decided (`row`, `seq`, `end`: no kept place, `bottom`: its row never came; nil while
    /// pending).
    private(set) var placeHow: String?
    /// The decided place, held through size changes until the reader moves (``AgentPaneMetalPlace/Held``).
    private var held: AgentPaneMetalPlace.Held?
    private static let placeWait: Duration = .seconds(3)
    private let placeDeadline = DemandTimer(owner: "agent-pane.metal.place")
    /// Whether the first frame at the reader's place was logged; how long the half showed nothing a reader saw.
    private var loggedPlace = false
    private var blank = AgentPaneMetalBlankClock()
    /// The pane, for whether its page drew (``AgentPaneModel/hasPainted``): before it, nothing on either half.
    private(set) weak var pane: AgentPaneView?
    /// Keeps the reader's place while this view is the one they read (Metal only).
    let keeper = AgentPaneMetalPlaceKeeper()
    let keys = AgentPaneMetalKeys()
    /// What happened since the last seed, ms after it (`place_steps`): the tail, the reset, the place, the frame.
    private(set) var seedTime = Date()
    private(set) var steps: [String] = []
    /// How long making the view took (its shaders compile then), ms: the first seed's steps start with it.
    private var made: Int?
    /// What a launch's prepared feed made of the chat before this side took it (``adopt(_:)``), until the half is
    /// laid out at its size.
    private var launchChanges: [AgentPaneMetalRelay.Change] = []
    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "metal-transcript")

    private init?() {
        let began = Date()
        let presenter = MacAgentPanePresenter()
        guard let view = MetalTranscriptNSView(presenter: presenter, icons: AgentPaneMetalIcons.draw) else { return nil }
        self.view = view
        self.presenter = presenter
        cover = AgentPaneMetalCover { [presenter] dark in presenter.palette(dark: dark).background }
        feed = AgentPaneMetalFeed(apply: Self.delivery(to: self))
        // Never white before the first frame: the layer clears to the presenter's page (dark in dark).
        view.layer?.backgroundColor = view.surface.palette.background.cgColor
        made = Int(Date().timeIntervalSince(began) * 1000)
        let accessibility = view.surface.onFrame
        view.surface.onFrame = { [weak self] in
            accessibility?()
            self?.frameDrawn()
        }
    }

    /// Where the feed's changes go: the main actor, each with when the feed made it off the main thread (a reset's step
    /// tells that from its wait for the main queue, `place_steps`).
    private static func delivery(to side: AgentPaneMetalSide) -> @Sendable (AgentPaneMetalFeed.Change, Int) -> Void {
        { [weak side] change, newest in
            let made = Date()
            MainDelivery().run { side?.takeRecords(change, newest: newest, made: made) }
        }
    }

    /// The selection colour the pane's page gets (`--cmux-text-selection`: its theme scope's `textSelection`), not
    /// the app theme's: a pane in its own scope (verifier on 7ca739a: Metal fit the app's dark selection colour on a
    /// light pane, (83,119,161) where React drew #99C5EB). True when it changed.
    @discardableResult
    private func matchSelection(_ pane: AgentPaneView) -> Bool {
        let color = pane.performWithTheme { pane.themeTokens.textSelection }
        let rgba = RGBA(Float(color.red), Float(color.green), Float(color.blue), Float(color.alpha))
        return presenter.setSelectionBase((rgba, rgba))
    }

    /// `pane`'s side; made when `create` (on with the launch switch).
    static func side(of pane: AgentPaneView, create: Bool) -> AgentPaneMetalSide? {
        if let side = objc_getAssociatedObject(pane, &key) as? AgentPaneMetalSide { return side }
        guard create, let side = AgentPaneMetalSide() else { return nil }
        side.view.onOpenLink = { [weak pane] url in pane?.openURL(url, []) }
        side.view.willUpdatePalette = { [weak pane, weak side] in
            guard let pane, let side else { return }
            side.matchSelection(pane)
            // What shows before the view's first frame: the page in the view's appearance now, not its first one.
            let page = side.presenter.palette(dark: AgentPaneMetalCover.isDark(side.view)).background
            side.view.layer?.backgroundColor = page.cgColor
        }
        side.view.onControl = { [weak pane, weak side] item, action in
            guard let pane, let side else { return }
            if side.rows.owns { return side.rows.run(action, item: item, pane: pane) }
            AgentPaneMetalControls(pane: pane, view: side.view, feed: side.feed).run(action, item: item)
        }
        side.view.onMenu = { [weak pane, weak side] pointed, point in
            guard let pane, let side, side.rows.owns else { return false }
            side.rows.menu(pointed, at: point, pane: pane)
            return true
        }
        side.view.onPointer = { [weak pane, weak side] pointer in
            if let pane, let side, side.rows.owns { side.rows.hover.took(pointer, side, pane) }
        }
        side.keys.watch(side, pane)
        side.view.surface.onPicture = { [weak pane, weak side] src in
            guard let pane, let side else { return }
            if let id = RichPicture.sentID(src) { return side.rows.want(picture: id) }
            if let id = RichPicture.liveID(src) { return side.rows.live.pictures.give(id, to: side.view) }
            AgentPaneMetalPictures(pane: pane, view: side.view).load(src)
        }
        objc_setAssociatedObject(pane, &key, side, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return side
    }

    /// The agent panes in the app's windows (`live`, `inject` and `select` reach these).
    static var panes: [AgentPaneView] {
        func panes(in view: NSView) -> [AgentPaneView] {
            (view as? AgentPaneView).map { [$0] } ?? view.subviews.flatMap { panes(in: $0) }
        }
        return NSApp.windows.compactMap(\.contentView).flatMap { panes(in: $0) }
    }

    /// The page's frame in `frame` while the pane's switch is on: its left half with the Metal transcript on the right, or
    /// all of it with Metal over its transcript (``AgentPaneMetalLayout``).
    static func split(_ pane: AgentPaneView, _ frame: NSRect) -> NSRect {
        guard let side = side(of: pane, create: AgentPaneMetalSwitch.atLaunch), side.on else {
            side(of: pane, create: false)?.leave(pane)
            return frame
        }
        if !side.yields, side.view.superview !== pane { pane.addSubview(side.view) }
        if !side.yields, side.cover.superview !== pane { pane.addSubview(side.cover, positioned: .above, relativeTo: side.view) }
        if side.windowShown == nil, pane.window?.isVisible == true { side.windowShown = Date() }
        side.pane = pane
        side.rows.ask(pane, on: true)
        side.seed(pane)
        guard !side.yields else { side.leave(pane); return frame }
        if side.matchSelection(pane) { side.view.refreshPalette() }
        // Side by side the right half; Metal only the page's frame above its composer (``AgentPaneMetalSolo``).
        side.presenter.footRoom = side.footRoom
        let zoom = pane.pageBoxZoom(nil)
        (side.presenter.zoom, side.view.zoom) = (zoom, zoom)
        side.matchButtons()
        side.view.surface.viewport.setPageHeight(frame.height / zoom)
        if let half = side.metalFrame(pane, frame) {
            AgentPaneMetalResize.move(side.view, cover: side.cover, to: half) { side.restoreHeld() }
            side.step("half \(Int(half.width))x\(Int(half.height))")
        }
        // A launch's prepared rows, laid out at the half's size and drawn in this pass, the one the window shows.
        if side.view.frame.width >= AgentPaneMetalResize.minimum, side.applyLaunchChanges(), let layer = side.view.layer as? CAMetalLayer, side.view.window?.isVisible == true {
            side.view.surface.drawIfNeeded(layer: layer, showsIndicator: false)
        }
        return side.pageFrame(pane, frame)
    }

    static func feed(_ pane: AgentPaneView, _ frames: [String]) {
        guard !frames.isEmpty, let side = side(of: pane, create: AgentPaneMetalSwitch.atLaunch), side.on else { return }
        side.seed(pane)
        let session = pane.model.sessionId
        side.feed?.take(frames, session: session, harness: session.flatMap { pane.model.transport.sessions.harness(of: $0) })
    }

    /// Turns the switch on or off in every pane on screen. On, each pane's page loads again (keeping its draft) so
    /// its whole chat flows past the Metal side, not only what arrives from now on.
    static func setEnabled(_ on: Bool) {
        for pane in panes {
            guard let side = side(of: pane, create: on), side.on != on else { continue }
            side.on = on
            pane.needsLayout = true
            if on { pane.reloadForPerson() }
        }
    }

    /// Draws the chat before its page boots: the records the app kept for it (``AgentPaneTailCache``, what the page's
    /// own cached snapshot is drawn from), in memory or read off the main thread from disk, go into the feed as a page
    /// of records would. The page's records then join them by seq (the same seqs are skipped), so nothing redraws.
    private func seed(_ pane: AgentPaneView) {
        guard let session = pane.model.sessionId, seeded != session else { return }
        keeper.leave(self)
        seeded = session
        // Where React's page opens: the last quit's (or a release's) wake state for the tab when it knows (its place,
        // or nil at its latest message), else the chat's kept place. The page then writes the wake's place over the
        // kept one, after this read: a tab left at its latest message with an older kept place opened Metal on that
        // place while React opened at the end (verify cc23b5d: `seed worked-user-41`, React by the end).
        place = pane.model.pendingWake?.place ?? AgentPaneScrollAnchors.shared?.anchor(for: session, tab: pane.model.tabKey())
        placeHow = nil
        held = nil
        seedTime = Date()
        steps = (made.map { ["made in \($0)"] } ?? []) + [place == nil ? "seed" : "seed \(place?.rowId ?? "")"]
        // A side's first seed takes its chat's rows the launch prepared (``AgentPaneMetalLaunchTails``), once.
        let launch = made == nil ? nil : AgentPaneTailCache.shared.metalLaunch.take(session)
        made = nil
        hold(session)
        // The page drawing starts a cover's blank stretch (no frame of the covered half comes to note it).
        pane.model.whenPainted { [weak self] in self?.step("page"); self?.noteBlank() }
        feed?.expect(session)
        // The rows its page last drew, else what the records path makes of its kept tail.
        if !rows.open(session, otherwise: { [weak self] in self?.seedRecords(session, launch: launch) }) { seedRecords(session, launch: launch) }
    }

    /// The rows pick changed: the pane's chat opens again from its page's whole history, drawn by the other path.
    func startAgain(_ pane: AgentPaneView) {
        guard on else { return }
        feed = AgentPaneMetalFeed(apply: Self.delivery(to: self))
        seeded = nil
        pane.needsLayout = true
        pane.reloadForPerson()
    }

    private func seedRecords(_ session: String, launch: AgentPaneMetalLaunchTails.Prepared?) {
        guard seeded == session else { return }
        if let tail = AgentPaneTailCache.shared.tail(for: session) {
            step("tail memory")
            if let batch = Self.batch(tail) { take(batch, session: session) }
            return
        }
        if let launch { return adopt(launch) }
        Self.seedFromDisk(session, file: AgentPaneTailCache.shared.disk?.url(for: session), feed: feed, since: seedTime) {
            [weak self] how in if self?.seeded == session { self?.step(how) }
        }
    }

    /// Takes a launch's prepared feed for the seeded chat and what it made so far: its reset, applied in this turn
    /// once the half has its size (``applyLaunchChanges()``), with no wait for the main queue the launch keeps busy.
    private func adopt(_ launch: AgentPaneMetalLaunchTails.Prepared) {
        feed = launch.feed
        let taken = launch.relay.attach(.init(deliver: Self.delivery(to: self)))
        let ready = taken.ready.map { "made \(Int($0.timeIntervalSince(seedTime) * 1000))" } ?? "pending"
        step("tail launch (\(ready))")
        launchChanges = taken.changes
    }

    /// Applies the changes a launch's prepared feed made before this side took it; true when there were any.
    func applyLaunchChanges() -> Bool {
        guard !launchChanges.isEmpty else { return false }
        let changes = launchChanges
        launchChanges = []
        for (change, newest) in changes { apply(change, newest: newest, made: nil) }
        return true
    }

    /// The verifier's launch marks: the first frame that drew any of the chat and the first at the reader's kept
    /// place, after its window was shown; and any frame after content showed whose view drew nothing.
    private func frameDrawn() {
        let drew = view.surface.lastVisible.contains { !$0.block.glyphs.isEmpty || !$0.block.rects.isEmpty }
        noteBlank()
        // A covered frame is not seen: the marks count from the first the reader sees.
        guard cover.isHidden else { return }
        keeper.drew(self)
        rows.drew()
        let now = Date()
        let shown = windowShown.map { Int(now.timeIntervalSince($0) * 1000) } ?? -1
        let launched = NSRunningApplication.current.launchDate.map { Int(now.timeIntervalSince($0) * 1000) } ?? -1
        if drew, steps.last?.hasPrefix("decide") == true { step("frame") }
        if loggedFirstContent, !loggedPlace, place == nil, drew {
            loggedPlace = true
            firstAtPlace = shown
            Self.logger.notice("first Metal frame at the reader's place at \(shown, privacy: .public)ms after window shown")
        }
        guard !loggedFirstContent, drew else { return }
        loggedFirstContent = true
        firstContent = (shown, launched)
        if place == nil, !loggedPlace { loggedPlace = true; firstAtPlace = shown }
        Self.logger.notice("first Metal frame with content at \(shown, privacy: .public)ms after window shown (\(launched, privacy: .public)ms after launch)")
    }

    /// The first frame at the reader's kept place, ms after the window showed.
    private(set) var firstAtPlace: Int?

    /// Times the half showing nothing a reader sees (``AgentPaneMetalBlankClock``): covered, or no row drawn, on screen,
    /// once the React half shows the chat (its page drew, or a relaunch's picture of it stands in).
    private func noteBlank() {
        let drew = view.surface.lastVisible.contains { !$0.block.glyphs.isEmpty || !$0.block.rects.isEmpty }
        blank.note(blank: !cover.isHidden || !drew, seen: AgentPaneMetalBlankClock.readerSees(view, pane: pane), why: {
            if !self.cover.isHidden { return "covered: " + self.steps.joined(separator: ", ") }
            let size = self.view.bounds.size, viewport = self.view.surface.viewport
            return "\(Int(size.width))x\(Int(size.height)) at \(Int(viewport.offset)) of "
                + "\(Int(self.view.surface.document.totalHeight)), \(self.view.surface.document.items.count) items"
        }())
    }

    /// A step of the seed's first 24 (a live chat resets on every history page; the first ones are the launch's).
    func step(_ what: String) {
        if steps.count < 24 { steps.append("\(what) \(Int(Date().timeIntervalSince(seedTime) * 1000))") }
    }

    /// Covers the view until the place for `session` is decided, for at most ``placeWait``: then the reader goes to
    /// the bottom, once.
    private func hold(_ session: String) {
        awaitingReset = true
        cover.match()
        cover.isHidden = false
        noteBlank()
        placeDeadline.schedule(after: Self.placeWait) { @MainActor [weak self] in
            guard let self, self.seeded == session, !self.cover.isHidden else { return }
            self.decide(at: nil, how: self.place == nil ? "end" : "bottom")
        }
    }

    /// Puts the reader where React puts them, once the kept place's row is in the chat (``AgentPaneMetalPlace``):
    /// the view's top `offset` into it. Decided once: later pages keep the reader by item (``setItemsKeepingPlace``).
    func restorePlace() {
        guard let wanted = place, !awaitingReset else { return }
        switch AgentPaneMetalPlace.find(wanted, in: view.surface.document.items, rows: rows.drawnRows) {
        case .row(let index): decide(at: (index, wanted.offset), how: "row")
        case .seq(let index): decide(at: (index, wanted.offset), how: "seq")
        case .notYet: return
        }
    }

    func decide(at place: (index: Int, offset: Double)?, how: String) {
        let viewport = view.surface.viewport, document = view.surface.document
        if let place {
            held = AgentPaneMetalPlace.Held(item: document.items[place.index].id, within: place.offset, viewport: viewport)
            _ = held?.restore(in: viewport)
        } else {
            viewport.scrollToBottom()
        }
        self.place = nil
        placeDeadline.cancel()
        placeHow = how
        cover.isHidden = true
        step("decide " + how)
        view.setNeedsRedraw()
    }

    /// At the half's new size, the reader back on the decided place, until they move the view.
    private func restoreHeld() {
        if held?.restore(in: view.surface.viewport) == false { held = nil }
    }

    /// The first frame with content: ms after the window was shown and after launch (`debug.metal_transcript` state).
    private(set) var firstContent: (shown: Int, launched: Int)?
    static var firstContent: [(shown: Int, launched: Int)] { panes.compactMap { side(of: $0, create: false)?.firstContent } }
    static var placeMarks: [(atPlace: Int?, blank: Int?, how: String?, why: String?, steps: [String])] {
        panes.compactMap { side(of: $0, create: false) }.map {
            ($0.firstAtPlace, $0.blank.value?.ms, $0.placeHow, $0.blank.value?.why, $0.steps)
        }
    }
}
#endif

extension AgentPaneView {
    /// The page's frame: `frame`, or its left half beside the Metal transcript (DEBUG, ``AgentPaneMetalSide``).
    func metalSplit(_ frame: NSRect) -> NSRect {
        #if DEBUG || CMUX_BENCH_HOOKS
        return AgentPaneMetalSide.split(self, frame)
        #else
        return frame
        #endif
    }

    /// A push to the page, read by the Metal side too while the switch is on (DEBUG).
    func metalFeed(_ event: AgentPaneTransportEvent) {
        #if DEBUG || CMUX_BENCH_HOOKS
        AgentPaneMetalSide.feed(self, event.frames)
        #endif
    }
}
