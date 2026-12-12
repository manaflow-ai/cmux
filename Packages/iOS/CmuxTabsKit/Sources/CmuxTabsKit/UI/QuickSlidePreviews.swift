#if os(iOS)
import Darwin
import SwiftUI

/// The dock's frozen previews: one still per tab of the active pane, drawn ahead of time from the
/// tab's own card (`TabsDataSource.card(for:)`, the picture the grid and the swipe's neighbours
/// show) laid out at the page's full size and scaled into the preview card, so a still is the page
/// at its real proportions. A slide over the dock then only swaps pictures: nothing is mounted or
/// drawn while it runs, and no tab shows an empty card because its page was not drawn in time
/// (Aziz, 2026-12-03: "warmly maintain frozen preview frames of all the tabs in the active pane").
///
/// Drawn by `TabsKitStill` (the card hosted as a page is, its layers drawn), never by SwiftUI's
/// `ImageRenderer`: that one drew a `Menu`'s button as a yellow prohibited sign, a prompt's bubble
/// as a gray bar down the edge and a share glyph in the system blue (Aziz, 2026-12-04).
///
/// Kept warm: a tab's still is drawn when the tab joins the pane, and again when what its card
/// shows changes (its `TabsKitStillWatch` hears it) or the tab is left; one still per display frame,
/// nearest the active tab first, and none while a quick slide, a swipe or a zoom runs (`held`) or
/// while a page scrolls under a finger or glides (the link runs in the default run loop mode only).
/// A still is a layout and a drawing of the whole page on the main thread (about 100 ms for a long
/// chat), so a card that keeps changing is drawn less and less often (`interval(after:)`).
///
/// The tab on screen whose page can be copied (`TabsDataSource.capturesLivePage(for:)`: a chat) is
/// the exception: its still is never drawn again because its card changed. The dock takes a
/// picture of the page on screen when it opens over it (`captureActive`), and the still is built
/// once more after the tab is left. A chat that streams under the reader's finger then costs no
/// still at all (Aziz, 2026-12-05: an old preview picture is a fair price for a page that never stalls).
/// A closed tab's still goes with it. The stills share `QuickSlidePreviewBudget.bytes`.
@MainActor @Observable final class QuickSlidePreviewStore {
    /// What every still depends on: the page and card sizes, the scale and the appearance.
    struct Layout: Equatable {
        var page: CGSize
        /// The still's size: the whole page at the dock card's scale (`QuickSlideGeometry.dockStillSize`;
        /// wider than the card where the card shows the page's band, iPhone Duo's inner display).
        var card: CGSize
        var scale: CGFloat
        var dark: Bool
        var typeSize: DynamicTypeSize
    }

    /// The stills, by tab. The dock's card reads its tab's.
    private(set) var stills: [TabsKitTab.ID: UIImage] = [:]

    /// Each tab's card, watched for what it shows (made with the still, kept with it).
    @ObservationIgnored private var watches: [TabsKitTab.ID: TabsKitStillWatch] = [:]
    /// How many watches each tab has had: a watch that fired lets go of itself, not of a later one.
    @ObservationIgnored private var watchCount: [TabsKitTab.ID: Int] = [:]
    @ObservationIgnored private var tabs: [TabsKitTab.ID: TabsKitTab] = [:]
    /// The pane's tabs, nearest the active one first: the order stale stills are drawn in.
    @ObservationIgnored private var order: [TabsKitTab.ID] = []
    @ObservationIgnored private var stale: Set<TabsKitTab.ID> = []
    @ObservationIgnored private var make: (@MainActor (TabsKitTab) -> AnyView)?
    @ObservationIgnored private var layout: Layout?
    @ObservationIgnored private var link: CADisplayLink?
    @ObservationIgnored private var target: LinkTarget?
    /// Stills drawn since launch (the trace), and the slowest one's time on the main thread.
    @ObservationIgnored private(set) var renders = 0
    @ObservationIgnored private(set) var slowestDraw: CFTimeInterval = 0
    /// When each still was last drawn: a tab whose card keeps changing (a streaming chat, a
    /// terminal printing) is drawn again at most every `minInterval`, not every frame.
    @ObservationIgnored private var drawnAt: [TabsKitTab.ID: CFTimeInterval] = [:]
    /// The least time between two drawings of a tab's still, where it is more than `minInterval`:
    /// it doubles each time the card changes again right after a drawing, up to `maxInterval`.
    @ObservationIgnored private var intervals: [TabsKitTab.ID: CFTimeInterval] = [:]
    @ObservationIgnored private var retry: Task<Void, Never>?
    /// The tab on screen, and whether a tab's page can be copied from the screen.
    @ObservationIgnored private var active: TabsKitTab.ID?
    @ObservationIgnored private var capturable: (@MainActor (TabsKitTab.ID) -> Bool)?
    /// The tabs screen's rect in its window (`QuickSlideScreenAnchor`): what `captureActive` copies.
    @ObservationIgnored weak var screen: UIView?
    /// Pictures taken from the screen since launch, and the slowest one's time on the main thread.
    @ObservationIgnored private(set) var captures = 0
    @ObservationIgnored private(set) var slowestCapture: CFTimeInterval = 0
    /// A still built after its tab was left waits this long after a picture taken from the screen:
    /// the landing's own frames and the first moments on the new tab draw nothing.
    nonisolated static let afterCapture: CFTimeInterval = 2
    nonisolated static let minInterval: CFTimeInterval = 0.5
    /// A streaming chat's still was drawn every 0.6 s for as long as it streamed, each drawing
    /// 80 to 110 ms of the main thread: a reader scrolling the chat saw the page stand for 3 to 5
    /// frames and jump (Aziz's recording of 2026-12-05). Now at most every 8 s, and never mid-scroll.
    nonisolated static let maxInterval: CFTimeInterval = 8

    /// The least time until a still is drawn again, for a card that changed `sinceDrawn` after its
    /// last drawing while it waited `current`: twice as long when the change came within two waits
    /// (the card keeps changing), `minInterval` again once it has been quiet for longer.
    nonisolated static func interval(after sinceDrawn: CFTimeInterval, current: CFTimeInterval) -> CFTimeInterval {
        sinceDrawn < current * 2 ? min(current * 2, maxInterval) : minInterval
    }
    /// Stills that came out one flat colour (the card drew nothing yet: no frame, no picture),
    /// by tab: never shown (the live card stands in) and drawn again, at most `blankTries` times.
    @ObservationIgnored private var blanks: [TabsKitTab.ID: Int] = [:]
    @ObservationIgnored private(set) var blankDraws = 0
    static let blankTries = 4

    /// `devswitch.tabs.stillsOnOpen` is `settled`: the tab on screen whose page the dock copies
    /// gets no still while it is on screen (not even its first), and two stills are never drawn in
    /// frames next to each other (`spacing`).
    @ObservationIgnored var paced = false {
        didSet {
            guard paced != oldValue else { return }
            watchKeyboard(paced)
            wake()
        }
    }
    /// With `paced`: a keyboard is up. No still is drawn until it is down again and `openHold` has
    /// passed: a still under its rise, or between two letters typed, is a stall the person feels,
    /// and the stills there are stay as they were until then.
    @ObservationIgnored private var keyboardUp = false
    @ObservationIgnored private var keyboardWatch: [any NSObjectProtocol] = []

    private func watchKeyboard(_ on: Bool) {
        let center = NotificationCenter.default
        for token in keyboardWatch { center.removeObserver(token) }
        keyboardWatch = []
        keyboardUp = false
        guard on else { return }
        keyboardWatch = [
            center.addObserver(forName: UIResponder.keyboardWillShowNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.keyboardUp = true }
            },
            center.addObserver(forName: UIResponder.keyboardDidHideNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.keyboardUp = false
                    self.notBefore = max(self.notBefore, CACurrentMediaTime() + Self.openHold)
                    self.wake()
                }
            },
        ]
    }

    isolated deinit {
        for token in keyboardWatch { NotificationCenter.default.removeObserver(token) }
    }
    /// With `paced`: from the page appearing or changing size, or a card changing what it shows,
    /// until the next still. The push, then the pages beside it (`StripNeighbourWake`), are done by
    /// then, and so is a keyboard's rise or fall (the cards follow the page's insets). The cards
    /// change too when the page closes (the root tab bar comes back): that page is gone before the
    /// hold ends, and draws nothing under its own pop.
    nonisolated static let openHold: CFTimeInterval = 0.9
    /// With `paced`: the least time between two stills, so the page answers a touch between them.
    nonisolated static let spacing: CFTimeInterval = 0.15
    @ObservationIgnored private var lastDraw: CFTimeInterval = 0
    @ObservationIgnored private var notBefore: CFTimeInterval = 0

    /// A quick slide, a swipe or a zoom runs: no still is drawn in their frames.
    @ObservationIgnored var held = false {
        didSet {
            if held {
                stopLink()
            } else {
                // The tabs were just used (a slide, a swipe, a zoom, or the app came back): stills
                // that waited out a rest are due now, as before `holdsAtRest`.
                if Self.holdsAtRest { for id in stale where intervals[id] == Self.restInterval { intervals[id] = nil } }
                if Self.holdsRetitled { for id in stale where intervals[id] == Self.retitleHold { intervals[id] = nil } }
                wake()
            }
        }
    }

    /// `devswitch.tabs.stillsAtRest` at `hold` (read once a launch; a DEBUG launch forces it with
    /// `CMUX_MOBILE_REST_FIX=stills` or `all`): the still of a tab that is not on screen, once
    /// drawn, is drawn again for a change of its card at most every `restInterval`, and when the
    /// tabs are next used. Today a card that keeps changing (a working agent's chat, a terminal
    /// printing, a page loading) has its still drawn again every `maxInterval` (8 s) for as long
    /// as the workspace is open: each drawing lays the whole card out and renders it on the main
    /// thread (110 to 130 ms on a busy simulator, 2026-12-11), under a page nobody touches, for a
    /// picture only the dock shows.
    nonisolated static let holdsAtRest: Bool = {
        #if DEBUG
        let forced = (ProcessInfo.processInfo.environment["CMUX_MOBILE_REST_FIX"] ?? "").split(separator: ",")
        if forced.contains("stills") || forced.contains("all") { return true }
        #endif
        return UserDefaults.standard.string(forKey: "devswitch.tabs.stillsAtRest") == "hold"
    }()
    nonisolated static let restInterval: CFTimeInterval = 60

    /// `devswitch.tabs.stillsOnRetitle` at `hold` (read once a launch; `CMUX_MOBILE_TABS_STILLS_RETITLE`
    /// says it for one DEBUG launch): a tab that is retitled, or whose address or loading state changes,
    /// keeps the still it has for `restInterval`, or until the tabs are next used. Today each such change
    /// lets the still's wait go (`sync`), so the still is drawn again half a second after its last
    /// drawing: the whole card laid out and rendered on the main thread (105 to 135 ms a title change
    /// on a simulator, 2026-12-11), under a page nobody touches, for a picture that shows the tab's
    /// page and not its title. A terminal whose program retitles it every few seconds, or a second
    /// agent naming its chat, did that for as long as the workspace was open.
    /// With `holdsRetitled`: the wait of a still whose tab's words changed. No timer ends it in a session:
    /// the tabs' next use does (`held`), or the card's own change, or another size or look.
    nonisolated static let retitleHold: CFTimeInterval = 86_400
    nonisolated static let holdsRetitled: Bool = {
        #if DEBUG
        if let asked = ProcessInfo.processInfo.environment["CMUX_MOBILE_TABS_STILLS_RETITLE"] { return asked == "hold" }
        #endif
        return UserDefaults.standard.string(forKey: "devswitch.tabs.stillsOnRetitle") == "hold"
    }()

    /// The pane's tabs as they are now (empty: the dock is off, every still goes). `make` builds a
    /// tab's card for a still, laid out at the page's size (`Layout.page`) with the screen's
    /// environment; the still scales it into the dock's card (`Layout.card`).
    func sync(_ list: [TabsKitTab], active: TabsKitTab.ID?, layout: Layout,
              capturable: (@MainActor (TabsKitTab.ID) -> Bool)? = nil, make: @escaping @MainActor (TabsKitTab) -> AnyView) {
        self.make = make
        self.active = active
        self.capturable = capturable
        if layout != self.layout {
            // Another size, scale or appearance: every still is drawn again (kept until then).
            self.layout = layout
            watches.removeAll()
            blanks.removeAll()
            stale = Set(list.map(\.id))
            if Self.holdsRetitled { for (id, wait) in intervals where wait == Self.retitleHold { intervals[id] = nil } }
            if paced { notBefore = CACurrentMediaTime() + Self.openHold }
        }
        let ids = Set(list.map(\.id))
        for id in Array(tabs.keys) where !ids.contains(id) { drop(id) }
        for tab in list where tabs[tab.id] != tab {
            // New, or its title, kind or page changed: its card is built again.
            let was = tabs[tab.id]
            let known = was != nil
            tabs[tab.id] = tab
            if Self.holdsRetitled, let was, was.id == tab.id, was.kind == tab.kind, was.viewID == tab.viewID, stills[tab.id] != nil {
                // The tab's own words changed (its title, its address, its loading state), not the page its
                // card is built from: the still it has stays until the tabs are next used (`held` ending) or
                // its card changes (its watch, kept, sets the wait then). A still already waiting keeps its wait.
                if !stale.contains(tab.id) { intervals[tab.id] = Self.retitleHold }
                stale.insert(tab.id)
                continue
            }
            watches[tab.id] = nil
            // A change like its card's own (`draw`'s watch): a tab that keeps changing waits longer
            // each time. Letting the wait go here drew a streaming chat's still every 0.5 s for as
            // long as it streamed in a tab beside the one on screen, its title changing with each
            // turn: 13% of a core and 25 stalls over 250 ms in 79 s (Time Profiler, 2026-12-08).
            // A tab that is left is still drawn at once (`refresh`).
            if TabsKitDevSwitch.pausesHiddenPages, known, let drawn = drawnAt[tab.id] {
                intervals[tab.id] = Self.interval(after: CACurrentMediaTime() - drawn, current: intervals[tab.id] ?? Self.minInterval)
            } else {
                intervals[tab.id] = nil
            }
            stale.insert(tab.id)
        }
        let center = list.firstIndex { $0.id == active } ?? 0
        order = list.indices.sorted { abs($0 - center) < abs($1 - center) }.map { list[$0].id }
        wake()
    }

    /// `id`'s page may show something new (it was just left): its still is drawn again.
    func refresh(_ id: TabsKitTab.ID) {
        guard tabs[id] != nil else { return }
        // Left by the person: drawn at once, however often its card changed before; a little
        // later when the dock just took its picture from the screen (`captureActive`).
        let captured = intervals[id] == Self.afterCapture && CACurrentMediaTime() - (drawnAt[id] ?? 0) < Self.afterCapture
        if !captured { intervals[id] = nil }
        stale.insert(id)
        wake()
    }

    /// Whether `id`'s still waits for the dock or for the tab to be left, not for its card's changes.
    private func followsScreen(_ id: TabsKitTab.ID) -> Bool {
        id == active && (stills[id] != nil || paced) && capturable?(id) == true
    }

    /// The dock opens over the tab on screen: where its page can be copied, its still becomes a
    /// picture of the screen as it is in this frame (the page under the bars, as the person sees
    /// it), scaled into the card. A copy of what is already drawn: no layout, no second page.
    /// Nothing happens (the still stays) for another kind of tab or when the copy fails.
    func captureActive() {
        #if DEBUG
        reportStillAges()
        #endif
        guard let id = active, tabs[id] != nil, capturable?(id) == true, let layout, let screen, let window = screen.window,
              layout.page.width >= 1, layout.card.width >= 1, layout.card.height >= 1 else { return }
        let start = CACurrentMediaTime()
        let origin = screen.convert(CGPoint.zero, to: window)
        let factor = layout.card.width / layout.page.width
        let format = UIGraphicsImageRendererFormat()
        format.scale = layout.scale
        format.opaque = true
        var drew = false
        let image = UIGraphicsImageRenderer(size: layout.card, format: format).image { context in
            context.cgContext.scaleBy(x: factor, y: factor)
            context.cgContext.translateBy(x: -origin.x, y: -origin.y)
            drew = window.drawHierarchy(in: window.bounds, afterScreenUpdates: false)
        }
        let end = CACurrentMediaTime()
        captures += 1
        slowestCapture = max(slowestCapture, end - start)
        guard drew, !Self.isFlat(image) else { return }
        stills[id] = image.preparingForDisplay() ?? image
        blanks[id] = nil
        // Its own still (the page without the bars) is built after the tab is left, not now.
        stale.remove(id)
        drawnAt[id] = end
        intervals[id] = Self.afterCapture
    }

    /// The most tabs `warmForDock` draws, and the youngest still it draws again.
    nonisolated static let warmLimit = 2
    nonisolated static let warmAge: CFTimeInterval = 0.5

    /// A hold on the strip that opens the dock is part-way, the screen still under the finger: the
    /// stills of the tabs beside the one on screen whose card changed since they were drawn are drawn
    /// now, nearest the active tab first, so the dock opens on them as they are and not as they were
    /// up to `maxInterval` ago. With the developer switch `tabs.hiddenPause` on only: a streaming
    /// chat's still keeps its wait while its tab is beside the page (`sync`), and this is the one
    /// drawing the dock takes (about 100 ms of the held, still screen) in place of one every 0.5 s.
    func warmForDock() {
        guard TabsKitDevSwitch.pausesHiddenPages, !held, make != nil else { return }
        let now = CACurrentMediaTime()
        var left = Self.warmLimit
        for id in order where left > 0 && id != active && stale.contains(id) && now - (drawnAt[id] ?? 0) > Self.warmAge {
            draw(id)
            left -= 1
        }
        #if DEBUG
        let drawn = Self.warmLimit - left
        if drawn > 0 {
            let center = NotificationCenter.default
            center.post(name: Notification.Name("cmux.perf.count"), object: nil, userInfo: ["name": "dock.warmDraws", "by": Double(drawn)])
            center.post(name: Notification.Name("cmux.perf.count"), object: nil,
                        userInfo: ["name": "dock.warmMs", "by": (CACurrentMediaTime() - now) * 1000])
        }
        #endif
    }

    /// The memory the stills take, in bytes.
    var bytes: Int {
        stills.values.reduce(0) { total, image in
            guard let cg = image.cgImage else { return total }
            return total + cg.bytesPerRow * cg.height
        }
    }

    /// `stills 50 bytes 31.2 MB scale 1.45 drawn 63 stale 0 blank 0 slowest 12.3 ms captured 2 slowest 6.1 ms`, for the trace.
    var summary: String {
        String(format: "stills %ld bytes %.1f MB scale %.2f drawn %ld stale %ld blank %ld slowest %.1f ms captured %ld slowest %.1f ms",
               stills.count, Double(bytes) / 1_048_576, layout?.scale ?? 0, renders, stale.count, blankDraws, slowestDraw * 1000,
               captures, slowestCapture * 1000)
    }

    private func drop(_ id: TabsKitTab.ID) {
        tabs[id] = nil
        watches[id] = nil
        stale.remove(id)
        drawnAt[id] = nil
        intervals[id] = nil
        blanks[id] = nil
        if stills[id] != nil { stills[id] = nil }
    }

    private func wake() {
        guard link == nil, !held, !stale.isEmpty, make != nil else { return }
        let target = LinkTarget { [weak self] in self?.step() ?? false }
        let link = CADisplayLink(target: target, selector: #selector(LinkTarget.frame(_:)))
        // Not `.common`: a drawing in a scroll's own frames is a stall the reader sees. The link
        // fires again when the page comes to rest.
        link.add(to: .main, forMode: .default)
        self.target = target
        self.link = link
    }

    private func stopLink() {
        link?.invalidate()
        link = nil
        target = nil
    }

    #if DEBUG
    /// Measurement only (the developer performance dashboard): as the dock opens, how old each
    /// other tab's still is (seconds since it was drawn) and whether its card changed since
    /// (`stale`). The longest age is the gauge `dock.stillAgeMax`; the event `dock.stills` lists
    /// each as `age/stale`.
    private func reportStillAges() {
        let now = CACurrentMediaTime()
        let seen = tabs.keys.filter { $0 != active && stills[$0] != nil }
            .map { (age: now - (drawnAt[$0] ?? now), stale: stale.contains($0)) }
        guard let oldest = seen.map(\.age).max() else { return }
        let center = NotificationCenter.default
        center.post(name: Notification.Name("cmux.perf.gauge"), object: nil, userInfo: ["name": "dock.stillAgeMax", "value": oldest])
        let detail = seen.map { String(format: "%.2f/%@", $0.age, $0.stale ? "stale" : "current") }.joined(separator: " ")
        center.post(name: Notification.Name("cmux.perf.event"), object: nil, userInfo: ["name": "dock.stills", "detail": detail])
    }
    #endif

    /// Draws the next stale still that is due; false when none is (a later one waits for its turn).
    private func step() -> Bool {
        let now = CACurrentMediaTime()
        // The tab on screen whose page the dock copies waits, stale, until it is left (`sync` wakes
        // the link then): whatever made it stale (its card, or its title or loading state with each
        // turn of a streaming chat), a drawing now is 70 to 90 ms of the frames the reader scrolls
        // (8 in a 200 s bench run), for a picture the dock replaces when it opens.
        let due = { (id: TabsKitTab.ID) in
            !self.followsScreen(id) && now - (self.drawnAt[id] ?? 0) >= (self.intervals[id] ?? Self.minInterval)
        }
        guard !held, let next = order.first(where: { stale.contains($0) && due($0) }) else {
            stopLink()
            if !held, stale.contains(where: { !followsScreen($0) }) { wakeLater() }
            return false
        }
        // Paced, a keyboard up: nothing until it is down (its hide wakes the link).
        if paced, keyboardUp {
            stopLink()
            return false
        }
        // Paced: this frame is left to the page; the still is drawn on a later one.
        if paced, now < notBefore || now - lastDraw < Self.spacing { return true }
        draw(next)
        return true
    }

    /// Stale stills drawn too recently: the link starts again once the soonest is due.
    private func wakeLater() {
        retry?.cancel()
        // A redraw cadence for still pictures, not synchronization.
        let now = CACurrentMediaTime()
        let soonest = stale.filter { !followsScreen($0) }
            .map { (drawnAt[$0] ?? 0) + (intervals[$0] ?? Self.minInterval) - now }.min() ?? Self.minInterval
        retry = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(max(soonest, 0.05) * 1000)))
            guard !Task.isCancelled else { return }
            self?.wake()
        }
    }

    private func draw(_ id: TabsKitTab.ID) {
        stale.remove(id)
        guard let tab = tabs[id], let make, let layout else { return }
        let start = CACurrentMediaTime()
        #if DEBUG
        // For the developer performance dashboard and the chat open bench (the `cmux.perf.count`
        // notifications the chat's counters use): stills drawn, and the main thread's own time in them.
        let cpuStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        defer {
            let cpu = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpuStart) / 1e6
            let name = Notification.Name("cmux.perf.count")
            NotificationCenter.default.post(name: name, object: nil, userInfo: ["name": "tabs.stills", "by": 1.0])
            NotificationCenter.default.post(name: name, object: nil, userInfo: ["name": "tabs.stillCpuMs", "by": cpu])
        }
        #endif
        let card = make(tab)
        let watch: TabsKitStillWatch
        if let kept = watches[id] {
            watch = kept
        } else {
            let made = (watchCount[id] ?? 0) &+ 1
            watchCount[id] = made
            watch = TabsKitStillWatch(card, layout: layout.page) { [weak self] in
                // What the card shows changed (its page's snapshot, the Mac's screen, a chat's last
                // turn): drawn again on a later frame.
                guard let self, self.tabs[id] != nil else { return }
                // The watch has said what it is for, and is let go until the next drawing makes
                // another: its graph laid the whole card out again on every later change too (a
                // streaming chat's page of transcript with each token, 2.8 s of the main thread in
                // a 200 s bench run, in the run loop's observers beside the reader's scroll).
                Task { @MainActor [weak self] in
                    guard let self, self.watchCount[id] == made else { return }
                    self.watches[id] = nil
                }
                // Not the tab on screen whose page the dock copies: its card changes with every token
                // of a streaming answer, and each drawing would stall the page the reader scrolls.
                guard !self.followsScreen(id) else { return }
                // Paced: whatever changed the card (the page's insets with a keyboard or the root
                // tab bar, a turn landing) is likely still moving the page.
                if self.paced { self.notBefore = max(self.notBefore, CACurrentMediaTime() + Self.openHold) }
                if Self.holdsAtRest, self.stills[id] != nil {
                    // A still that exists waits `restInterval` for its next drawing, or for the
                    // tabs to be used (`held` ending), whichever is first.
                    self.intervals[id] = Self.restInterval
                    self.stale.insert(id)
                    self.wake()
                    return
                }
                let sinceDrawn = CACurrentMediaTime() - (self.drawnAt[id] ?? 0)
                self.intervals[id] = Self.interval(after: sinceDrawn, current: self.intervals[id] ?? Self.minInterval)
                self.stale.insert(id)
                self.wake()
            }
        }
        watches[id] = watch
        watch.arm()
        let image = TabsKitStill.image(card, layout: layout.page, output: layout.card, scale: layout.scale,
                                       style: layout.dark ? .dark : .light)
        let end = CACurrentMediaTime()
        #if DEBUG
        TabsKitBodyProbe.note("still")
        #endif
        renders += 1
        drawnAt[id] = end
        lastDraw = end
        slowestDraw = max(slowestDraw, end - start)
        guard let image else { return }
        if Self.isFlat(image) {
            // Nothing drawn yet: kept off the dock (a flat card read as an empty rect) and tried
            // again on a later frame, a few times; its card's change redraws it after that.
            blankDraws += 1
            let tries = (blanks[id] ?? 0) + 1
            blanks[id] = tries
            if tries < Self.blankTries { stale.insert(id) }
            return
        }
        blanks[id] = nil
        // Converted now, between slides, into the format the screen draws: a drawn image is
        // converted when first shown, on the main thread, and a slow slide that rests on
        // each tab showed a new one every few frames (12 tabs: 2 hitches to 14, fleet run ae5a5472).
        stills[id] = image.preparingForDisplay() ?? image
    }

    /// Whether `image` is one colour: every pixel (at most 512 by 1024 of them; a still is a 190-point
    /// card at 2x at most) within a few levels of the first. A grid of samples read a fresh shell (a
    /// prompt's few glyphs on an empty page, 5 points tall in the card) as flat, and averaging read
    /// a terminal's thin text on its dark ground as flat.
    nonisolated static func isFlat(_ image: UIImage) -> Bool {
        guard let cg = image.cgImage else { return true }
        let w = min(cg.width, 512), h = min(cg.height, 1024)
        guard w > 0, h > 0 else { return true }
        var px = [UInt32](repeating: 0, count: w * h)
        return px.withUnsafeMutableBufferPointer { buf -> Bool in
            guard let base = buf.baseAddress,
                  let ctx = CGContext(data: base, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return true }
            ctx.interpolationQuality = .none
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            let first = buf[0]
            @inline(__always) func near(_ a: UInt32, _ b: UInt32) -> Bool {
                for shift: UInt32 in [0, 8, 16] {
                    let x = Int((a >> shift) & 0xff), y = Int((b >> shift) & 0xff)
                    if abs(x - y) > 12 { return false }
                }
                return true
            }
            for v in buf where v != first && !near(v, first) { return false }
            return true
        }
    }
}

/// Marks the tabs screen's rect in its window for `QuickSlidePreviewStore.captureActive`.
struct QuickSlideScreenAnchor: UIViewRepresentable {
    var store: QuickSlidePreviewStore

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        return view
    }

    func updateUIView(_ view: UIView, context: Context) { store.screen = view }
}

/// A display link's target that holds no strong reference to its owner.
/// The link stops itself when its step has nothing to do, so a store that went away (its screen
/// closed while stills were pending: `self?.step()` is nil) leaves no link firing every frame.
@MainActor private final class LinkTarget: NSObject {
    let step: @MainActor () -> Bool
    init(step: @escaping @MainActor () -> Bool) { self.step = step }
    @objc func frame(_ link: CADisplayLink) { if !step() { link.invalidate() } }
}
#endif
