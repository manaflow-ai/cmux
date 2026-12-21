import AppKit
#if DEBUG || CMUX_BENCH_HOOKS
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import CmuxNextDesign
import CmuxNextDesignTokens
import CmuxNextIcons
import CmuxNextWakeups
import ObjectiveC
import os

/// The debug switch beside the React pane (`CMUX_METAL_TRANSCRIPT=1`, or `debug.metal_transcript` `live`): an agent
/// chat pane keeps the React page, composer included, on its left half and draws the same chat's records in a
/// ``MetalTranscriptNSView`` on its right half, fed by the frames the page gets (``AgentPaneMetalFeed``).
///
/// Each pane holds its own side (an associated object): on from the launch switch, or as `live` set it on the panes
/// in the app's windows then.
@MainActor
final class AgentPaneMetalSide {
    private static var key: UInt8 = 0

    let view: MetalTranscriptNSView
    private let presenter: MacAgentPanePresenter
    /// This pane's switch: its view shows and its feed reads frames while it is on.
    private(set) var on = MetalTranscriptDebug.isEnabled
    private(set) var feed: AgentPaneMetalFeed?
    /// The newest seq the view has drawn (an injected record goes after it).
    private var newestSeq = 0
    /// The chat whose kept records seeded the view (``seed(_:)``).
    private var seeded: String?
    /// Images already decoded into the view: a rebuild hands every image again, and these are not decoded twice.
    private var imagesSet: Set<String> = []
    /// When the pane's window was first seen on screen, and whether the first frame with content was logged.
    private var windowShown: Date?
    private var loggedFirstContent = false
    /// Where the reader left the chat (the place React restores, ``AgentPaneScrollAnchors``), until its row is drawn.
    private var place: AgentPaneScrollAnchor?
    /// From a chat's seed (a launch or a chat switch) until its place is decided the view is covered in the page's
    /// colour: it shows nothing rather than the last chat's rows or a wrong place (verify 9fd0e4ac cold2: white, then
    /// one place, then another 6 s later; blank frames on chat switches). Uncovered once: at the kept row, at the
    /// anchor's record, at the bottom when there is no kept place, or at the bottom when the row never came
    /// (``placeWait``).
    private let cover: AgentPaneMetalCover
    /// The chat whose items the view holds is not the seeded one yet (its reset is pending): no place is looked up in
    /// the last chat's rows, whose ids (`u12`) another chat reuses.
    private var awaitingReset = false
    /// How the place was decided (`row`, `seq`, `end`: no kept place, `bottom`: its row never came; nil while
    /// pending).
    private(set) var placeHow: String?
    private static let placeWait: Duration = .seconds(3)
    private let placeDeadline = DemandTimer(owner: "agent-pane.metal.place")
    /// Whether the first frame at the reader's place was logged; how long the half showed nothing a reader saw.
    private var loggedPlace = false
    private var blank = AgentPaneMetalBlankClock()
    /// The pane, for whether its page drew (``AgentPaneModel/hasPainted``): before it, nothing on either half.
    private weak var pane: AgentPaneView?
    /// What happened since the last seed, ms after it (`place_steps`): the tail, the reset, the place, the frame.
    private var seedTime = Date()
    private(set) var steps: [String] = []
    /// How long making the view took (its shaders compile then), ms: the first seed's steps start with it.
    private var made: Int?
    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "metal-transcript")

    private init?() {
        let began = Date()
        Self.registerIcons()
        let presenter = MacAgentPanePresenter()
        guard let view = MetalTranscriptNSView(presenter: presenter) else { return nil }
        self.view = view
        self.presenter = presenter
        cover = AgentPaneMetalCover { [presenter] dark in presenter.palette(dark: dark).background }
        feed = AgentPaneMetalFeed { [weak self] change, newest in
            MainDelivery().run { self?.apply(change, newest: newest) }
        }
        // Never white before the first frame: the layer clears to the presenter's page (dark in dark).
        view.layer?.backgroundColor = view.surface.palette.background.cgColor
        made = Int(Date().timeIntervalSince(began) * 1000)
        let accessibility = view.surface.onFrame
        view.surface.onFrame = { [weak self] in
            accessibility?()
            self?.frameDrawn()
        }
    }

    /// The pane draws its icons from the cmux icon pack, not SF Symbols: each one the presenter names is registered
    /// as a named image under its atlas name (``MacAgentPaneMarks/icon(_:)``), which the atlas looks up by name.
    private static func registerIcons() {
        for name in MacAgentPaneMarks.packIcons where NSImage(named: MacAgentPaneMarks.icon(name)) == nil {
            let image = NSImage.icon(IconName(name), size: 20)
            image.isTemplate = true
            image.setName(MacAgentPaneMarks.icon(name))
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
    private static func side(of pane: AgentPaneView, create: Bool) -> AgentPaneMetalSide? {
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
            AgentPaneMetalControls(pane: pane, view: side.view, feed: side.feed).run(action, item: item)
        }
        objc_setAssociatedObject(pane, &key, side, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return side
    }

    /// The agent panes in the app's windows (`live`, `inject` and `select` reach these).
    private static var panes: [AgentPaneView] {
        func panes(in view: NSView) -> [AgentPaneView] {
            (view as? AgentPaneView).map { [$0] } ?? view.subviews.flatMap { panes(in: $0) }
        }
        return NSApp.windows.compactMap(\.contentView).flatMap { panes(in: $0) }
    }

    /// The page's frame in `frame`: its left half while the pane's switch is on, the Metal transcript on the right.
    static func split(_ pane: AgentPaneView, _ frame: NSRect) -> NSRect {
        guard let side = side(of: pane, create: MetalTranscriptDebug.isEnabled), side.on else {
            let off = side(of: pane, create: false)
            off?.view.removeFromSuperview()
            off?.cover.removeFromSuperview()
            return frame
        }
        if side.view.superview !== pane { pane.addSubview(side.view) }
        if side.cover.superview !== pane { pane.addSubview(side.cover, positioned: .above, relativeTo: side.view) }
        if side.windowShown == nil, pane.window?.isVisible == true { side.windowShown = Date() }
        side.pane = pane
        side.seed(pane)
        if side.matchSelection(pane) { side.view.refreshPalette() }
        if let half = AgentPaneMetalResize.half(of: frame, current: side.view.frame) {
            AgentPaneMetalResize.move(side.view, cover: side.cover, to: half)
        }
        let half = (frame.width / 2).rounded(.down)
        return NSRect(x: frame.minX, y: frame.minY, width: half, height: frame.height)
    }

    static func feed(_ pane: AgentPaneView, _ frames: [String]) {
        guard !frames.isEmpty, let side = side(of: pane, create: MetalTranscriptDebug.isEnabled), side.on else { return }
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

    /// `debug.metal_transcript` `inject`: `items` as the daemon's records into the chat of the pane showing
    /// `session` (or the first pane with a Metal side), so the page and the Metal side draw the same records.
    /// Returns the pane's session and how many frames went in.
    static func inject(_ items: [TranscriptItem], session: String?) -> (session: String, frames: Int)? {
        guard let pane = panes.first(where: {
            side(of: $0, create: false)?.on == true && (session == nil || $0.model.sessionId == session)
        }), let id = pane.model.sessionId, let socket = pane.model.transport.socket,
            let side = side(of: pane, create: false) else { return nil }
        var records = AgentPaneMetalInject(session: id, after: side.newestSeq)
        records.add(items)
        records.finishTurn()
        for frame in records.frames { socket.receiveLocalReply(frame) }
        return (id, records.frames.count)
    }

    /// `debug.metal_transcript` `press`: the control at `point` (from the top-left of `session`'s live side, else the
    /// shown one's) runs as a click's would. Returns its action.
    static func press(at point: CGPoint, session: String?) -> String? {
        guard let view = shownPane(session).flatMap({ side(of: $0, create: false)?.view }),
              let ref = view.surface.viewport.control(at: point),
              let (item, control) = view.surface.document.control(ref) else { return nil }
        view.onControl?(item, control.action)
        return control.action
    }

    /// `debug.metal_transcript` `page_click`: a click on the `nth` (default the last) element matching `selector` in
    /// `session`'s live side's React page, else the shown one's.
    static func clickPage(_ selector: String, nth: Int?, session: String?) -> Bool {
        guard let pane = shownPane(session),
              let data = try? JSONSerialization.data(withJSONObject: [selector]) else { return false }
        let json = String(decoding: data, as: UTF8.self).dropFirst().dropLast()
        let index = nth.map(String.init) ?? "all.length - 1"
        pane.evaluateScript("(() => { const all = document.querySelectorAll(\(json)); all[\(index)]?.click(); })();")
        return true
    }

    /// Which side `press` reads for `session`, for its reply when nothing is there: the chat, its size, its scroll.
    static func pressTarget(_ session: String?) -> String {
        guard let pane = shownPane(session), let view = side(of: pane, create: false)?.view else { return "no live side" }
        let size = view.bounds.size, offset = view.surface.viewport.offset
        return "\(pane.model.sessionId ?? "-") \(Int(size.width))x\(Int(size.height)) at \(Int(offset))"
    }

    /// `session`'s live side, else the one on screen, else the first: other workspaces' sides stay live.
    private static func shownPane(_ session: String?) -> AgentPaneView? {
        let live = panes.compactMap { pane in side(of: pane, create: false).flatMap { $0.on ? (pane, $0.view) : nil } }
        let named = session.flatMap { id in live.first { $0.0.model.sessionId == id } }
        let shown = live.first { $0.1.window?.isVisible == true && !$0.1.isHiddenOrHasHiddenAncestor }
        return (named ?? shown ?? live.first)?.0
    }

    /// Every live side's view (DEBUG automation: `debug.metal_transcript` `select`).
    static var views: [MetalTranscriptNSView] { panes.compactMap { side(of: $0, create: false) }.filter(\.on).map(\.view) }
    static var paneCount: Int { views.count }

    /// Draws the chat before its page boots: the records the app kept for it (``AgentPaneTailCache``, what the page's
    /// own cached snapshot is drawn from), in memory or read off the main thread from disk, go into the feed as a page
    /// of records would. The page's records then join them by seq (the same seqs are skipped), so nothing redraws.
    private func seed(_ pane: AgentPaneView) {
        guard let session = pane.model.sessionId, seeded != session else { return }
        seeded = session
        place = AgentPaneScrollAnchors.shared?.anchor(for: session, tab: pane.model.tabKey())
        placeHow = nil
        seedTime = Date()
        steps = (made.map { ["made in \($0)"] } ?? []) + [place == nil ? "seed" : "seed \(place?.rowId ?? "")"]
        made = nil
        hold(session)
        // The page drawing starts a cover's blank stretch (no frame of the covered half comes to note it).
        pane.model.whenPainted { [weak self] in self?.step("page"); self?.noteBlank() }
        if let tail = AgentPaneTailCache.shared.tail(for: session) {
            step("tail memory")
            take(tail, session: session)
            return
        }
        let file = AgentPaneTailCache.shared.disk?.url(for: session)
        Task { [weak self] in
            let kept = await Self.keptTail(session, file: file)
            guard let self, seeded == session else { return }
            step(kept.how)
            if let tail = kept.tail { take(tail, session: session) }
        }
    }

    /// The verifier's launch marks: the first frame that drew any of the chat and the first at the reader's kept
    /// place, after its window was shown; and any frame after content showed whose view drew nothing.
    private func frameDrawn() {
        let drew = view.surface.lastVisible.contains { !$0.block.glyphs.isEmpty || !$0.block.rects.isEmpty }
        noteBlank()
        // A covered frame is not seen: the marks count from the first the reader sees.
        guard cover.isHidden else { return }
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
        let seen = view.window?.isVisible == true && !view.isHiddenOrHasHiddenAncestor
            && view.bounds.width >= AgentPaneMetalResize.minimum
            && (pane?.model.hasPainted == true || pane?.ground.standsOverPicture == true)
        blank.note(blank: !cover.isHidden || !drew, seen: seen, why: {
            if !self.cover.isHidden { return "covered: " + self.steps.joined(separator: ", ") }
            let size = self.view.bounds.size, viewport = self.view.surface.viewport
            return "\(Int(size.width))x\(Int(size.height)) at \(Int(viewport.offset)) of "
                + "\(Int(self.view.surface.document.totalHeight)), \(self.view.surface.document.items.count) items"
        }())
    }

    /// A step of the seed's first 24 (a live chat resets on every history page; the first ones are the launch's).
    private func step(_ what: String) {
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
    private func restorePlace() {
        guard let wanted = place, !awaitingReset else { return }
        switch AgentPaneMetalPlace.find(wanted, in: view.surface.document.items) {
        case .row(let index): decide(at: (index, wanted.offset), how: "row")
        case .seq(let index): decide(at: (index, wanted.offset), how: "seq")
        case .notYet: return
        }
    }

    private func decide(at place: (index: Int, offset: Double)?, how: String) {
        let viewport = view.surface.viewport, document = view.surface.document
        if let place {
            viewport.followsBottom = false
            viewport.setOffset(document.top(of: document.firstBlock(ofItem: place.index)) + place.offset, byReader: false)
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

    /// The first frame with content: ms after the window was shown and after launch (`debug.metal_transcript` state).
    private(set) var firstContent: (shown: Int, launched: Int)?
    static var firstContent: [(shown: Int, launched: Int)] { panes.compactMap { side(of: $0, create: false)?.firstContent } }
    static var placeMarks: [(atPlace: Int?, blank: Int?, how: String?, why: String?, steps: [String])] {
        panes.compactMap { side(of: $0, create: false) }.map {
            ($0.firstAtPlace, $0.blank.value?.ms, $0.placeHow, $0.blank.value?.why, $0.steps)
        }
    }

    private func apply(_ change: AgentPaneMetalFeed.Change, newest: Int) {
        newestSeq = newest
        switch change {
        case .reset(let items, let images):
            if items.isEmpty { imagesSet = [] }
            view.setItemsKeepingPlace(items)
            awaitingReset = false
            step("reset \(items.count)")
            for (id, data) in images where !imagesSet.contains(id) { setImage(data, id) }
            if place != nil { restorePlace() } else if !cover.isHidden { decide(at: nil, how: "end") }
        case .ops(let ops, let kept):
            view.keepingItem(kept) { for op in ops {
                switch op {
                case .append(let item): view.append([item])
                case .appendText(let bytes): view.appendText(bytes)
                case .replace(let index, let item): view.replaceItem(at: index, with: item)
                case .image(let id, let data): setImage(data, id)
                case .rebuild: break
                }
            } }
            if place != nil { restorePlace() }
        }
    }

    private func setImage(_ base64: String, _ id: String) {
        guard let data = Data(base64Encoded: base64), let image = NSBitmapImageRep(data: data)?.cgImage else { return }
        imagesSet.insert(id)
        view.surface.setImage(image, forItemID: id)
        view.setNeedsRedraw()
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
