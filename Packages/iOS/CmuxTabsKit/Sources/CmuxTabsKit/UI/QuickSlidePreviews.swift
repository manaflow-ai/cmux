#if os(iOS)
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

    /// No still is drawn before this time: from a page appearing or changing size, or a tab being
    /// left, for `openHold`, so the push or the slide that showed the page draws nothing else in its
    /// frames. A still of a long chat is 100 to 190 ms of the main thread: drawn as the chat opened it
    /// was the open's two frames over 100 ms (the chat bench, 2026-12-15; the same finding as #81704,
    /// whose switch was off by default and was removed).
    @ObservationIgnored private var notBefore: CFTimeInterval = 0
    nonisolated static let openHold: CFTimeInterval = 0.9
    /// The least time between two stills, so the page answers a touch between them.
    nonisolated static let spacing: CFTimeInterval = 0.15
    @ObservationIgnored private var lastDraw: CFTimeInterval = 0
    /// A keyboard is up: nothing is drawn until it is down again and `openHold` has passed (a still
    /// under its rise, or between two letters typed, is a stall the person feels).
    @ObservationIgnored private var keyboardUp = false
    @ObservationIgnored private var keyboardWatch: [any NSObjectProtocol] = []
    private let notifications: NotificationCenter
    /// The time the pace is kept on, and who calls ``frame()``: nil is the screen's (`CACurrentMediaTime`
    /// and a display link). A test passes its own clock and calls ``frame()`` itself, so what it sees
    /// does not depend on how busy the Mac running it is: in a whole kit's run a display link in the
    /// run loop's default mode and a wall-clock wait drew nothing within 10 s (cmux#85266).
    private let clock: (@MainActor () -> CFTimeInterval)?

    /// `notifications` is the keyboard's center; a test passes its own, so another test's keyboard
    /// shown on the shared center (a terminal's, with no hide after it) holds none of these stills.
    init(notifications center: NotificationCenter = .default, clock: (@MainActor () -> CFTimeInterval)? = nil) {
        LinkTarget.stalledUntil = CACurrentMediaTime() + 11 // PROBE
        notifications = center
        self.clock = clock
        keyboardWatch = [
            center.addObserver(forName: UIResponder.keyboardWillShowNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.keyboardUp = true }
            },
        ]
        // Down as soon as it starts to go (`openHold` covers its fall), or once it is gone: a hide missed
        // would leave every still undrawn.
        for name in [UIResponder.keyboardWillHideNotification, UIResponder.keyboardDidHideNotification] {
            keyboardWatch.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.keyboardUp else { return }
                    self.keyboardUp = false
                    self.holdOff(Self.openHold)
                    self.wake()
                }
            })
        }
    }

    isolated deinit {
        for token in keyboardWatch { notifications.removeObserver(token) }
    }

    private func now() -> CFTimeInterval { clock?() ?? CACurrentMediaTime() }

    private func holdOff(_ time: CFTimeInterval) {
        notBefore = max(notBefore, now() + time)
    }

    /// A quick slide, a swipe or a zoom runs: no still is drawn in their frames.
    @ObservationIgnored var held = false {
        didSet { if held { stopLink() } else { wake() } }
    }

    /// The pane's tabs as they are now (empty: the dock is off, every still goes). `make` builds a
    /// tab's card for a still, laid out at the page's size (`Layout.page`) with the screen's
    /// environment; the still scales it into the dock's card (`Layout.card`).
    func sync(_ list: [TabsKitTab], active: TabsKitTab.ID?, layout: Layout,
              capturable: (@MainActor (TabsKitTab.ID) -> Bool)? = nil, make: @escaping @MainActor (TabsKitTab) -> AnyView) {
        // The page appeared, changed size or look, or another tab is on screen: the frames of that
        // change draw no still. A tab retitled (a streaming chat's, every turn) holds nothing.
        if layout != self.layout || active != self.active || list.contains(where: { tabs[$0.id] == nil }) {
            holdOff(Self.openHold)
        }
        self.make = make
        self.active = active
        self.capturable = capturable
        if layout != self.layout {
            // Another size, scale or appearance: every still is drawn again (kept until then).
            self.layout = layout
            watches.removeAll()
            blanks.removeAll()
            stale = Set(list.map(\.id))
        }
        let ids = Set(list.map(\.id))
        for id in Array(tabs.keys) where !ids.contains(id) { drop(id) }
        for tab in list where tabs[tab.id] != tab {
            // New, or its title, kind or page changed: its card is built again.
            let known = tabs[tab.id] != nil
            tabs[tab.id] = tab
            watches[tab.id] = nil
            // A change like its card's own (`draw`'s watch): a tab that keeps changing waits longer
            // each time. Letting the wait go here drew a streaming chat's still every 0.5 s for as
            // long as it streamed in a tab beside the one on screen, its title changing with each
            // turn: 13% of a core and 25 stalls over 250 ms in 79 s (Time Profiler, 2026-12-08).
            // A tab that is left is still drawn at once (`refresh`).
            if TabsKitDevSwitch.pausesHiddenPages, known, let drawn = drawnAt[tab.id] {
                intervals[tab.id] = Self.interval(after: now() - drawn, current: intervals[tab.id] ?? Self.minInterval)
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
        let captured = intervals[id] == Self.afterCapture && now() - (drawnAt[id] ?? 0) < Self.afterCapture
        if !captured { intervals[id] = nil }
        stale.insert(id)
        // Drawn once the slide to the next tab is over.
        holdOff(Self.openHold)
        wake()
    }

    /// Whether `id`'s still waits for the dock or for the tab to be left, not for its card's changes.
    private func followsScreen(_ id: TabsKitTab.ID) -> Bool {
        // Not even its first still: the dock copies the screen when it opens over it (`captureActive`),
        // and a first still drawn as the chat opened stalled the open.
        id == active && capturable?(id) == true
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
        drawnAt[id] = now()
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
        let paced = self.now()
        var left = Self.warmLimit
        for id in order where left > 0 && id != active && stale.contains(id) && paced - (drawnAt[id] ?? 0) > Self.warmAge {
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
        guard clock == nil, link == nil, !held, !stale.isEmpty, make != nil else { return }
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
        let now = self.now()
        let seen = tabs.keys.filter { $0 != active && stills[$0] != nil }
            .map { (age: now - (drawnAt[$0] ?? now), stale: stale.contains($0)) }
        guard let oldest = seen.map(\.age).max() else { return }
        let center = NotificationCenter.default
        center.post(name: Notification.Name("cmux.perf.gauge"), object: nil, userInfo: ["name": "dock.stillAgeMax", "value": oldest])
        let detail = seen.map { String(format: "%.2f/%@", $0.age, $0.stale ? "stale" : "current") }.joined(separator: " ")
        center.post(name: Notification.Name("cmux.perf.event"), object: nil, userInfo: ["name": "dock.stills", "detail": detail])
    }
    #endif

    /// A frame of a store with its own clock (a test's): what the display link does on each
    /// frame. False when nothing was drawn.
    @discardableResult func frame() -> Bool {
        guard clock != nil, !held, !stale.isEmpty, make != nil else { return false }
        return step()
    }

    /// Draws the next stale still that is due; false when none is (a later one waits for its turn).
    private func step() -> Bool {
        let now = self.now()
        // The tab on screen whose page the dock copies waits, stale, until it is left (`sync` wakes
        // the link then): whatever made it stale (its card, or its title or loading state with each
        // turn of a streaming chat), a drawing now is 70 to 90 ms of the frames the reader scrolls
        // (8 in a 200 s bench run), for a picture the dock replaces when it opens.
        let due = { (id: TabsKitTab.ID) in
            !self.followsScreen(id) && now - (self.drawnAt[id] ?? 0) >= (self.intervals[id] ?? Self.minInterval)
        }
        // A keyboard up: nothing until it is down (its hide wakes the link).
        if keyboardUp {
            stopLink()
            return false
        }
        // This frame is left to the page: the push, the slide, or the last still.
        if now < notBefore || now - lastDraw < Self.spacing {
            stopLink()
            wakeLater()
            return false
        }
        guard !held, let next = order.first(where: { stale.contains($0) && due($0) }) else {
            stopLink()
            if !held, stale.contains(where: { !followsScreen($0) }) { wakeLater() }
            return false
        }
        draw(next)
        return true
    }

    /// Stale stills drawn too recently: the link starts again once the soonest is due.
    private func wakeLater() {
        retry?.cancel()
        // A test's clock: its frames are called by hand (`frame()`).
        guard clock == nil else { return }
        // A redraw cadence for still pictures, not synchronization.
        let now = self.now()
        let due = stale.filter { !followsScreen($0) }
            .map { (drawnAt[$0] ?? 0) + (intervals[$0] ?? Self.minInterval) - now }.min() ?? Self.minInterval
        let soonest = max(due, notBefore - now, lastDraw + Self.spacing - now)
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
                let sinceDrawn = self.now() - (self.drawnAt[id] ?? 0)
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
        let paced = now()
        lastDraw = paced
        renders += 1
        drawnAt[id] = paced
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
    // PROBE (not for merge): a loaded host; the link's frames reach no store for 11 s after it is made.
    static var stalledUntil: CFTimeInterval = 0
    @objc func frame(_ link: CADisplayLink) {
        if CACurrentMediaTime() < Self.stalledUntil { return }
        if !step() { link.invalidate() }
    }
}
#endif
