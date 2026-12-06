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
/// A closed tab's still goes with it. The stills share `QuickSlidePreviewBudget.bytes`.
@MainActor @Observable final class QuickSlidePreviewStore {
    /// What every still depends on: the page and card sizes, the scale and the appearance.
    struct Layout: Equatable {
        var page: CGSize
        var card: CGSize
        var scale: CGFloat
        var dark: Bool
        var typeSize: DynamicTypeSize
    }

    /// The stills, by tab. The dock's card reads its tab's.
    private(set) var stills: [TabsKitTab.ID: UIImage] = [:]

    /// Each tab's card, watched for what it shows (made with the still, kept with it).
    @ObservationIgnored private var watches: [TabsKitTab.ID: TabsKitStillWatch] = [:]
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

    /// A quick slide, a swipe or a zoom runs: no still is drawn in their frames.
    @ObservationIgnored var held = false {
        didSet { if held { stopLink() } else { wake() } }
    }

    /// The pane's tabs as they are now (empty: the dock is off, every still goes). `make` builds a
    /// tab's card for a still, laid out at the page's size (`Layout.page`) with the screen's
    /// environment; the still scales it into the dock's card (`Layout.card`).
    func sync(_ list: [TabsKitTab], active: TabsKitTab.ID?, layout: Layout, make: @escaping @MainActor (TabsKitTab) -> AnyView) {
        self.make = make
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
            tabs[tab.id] = tab
            watches[tab.id] = nil
            intervals[tab.id] = nil
            stale.insert(tab.id)
        }
        let center = list.firstIndex { $0.id == active } ?? 0
        order = list.indices.sorted { abs($0 - center) < abs($1 - center) }.map { list[$0].id }
        wake()
    }

    /// `id`'s page may show something new (it was just left): its still is drawn again.
    func refresh(_ id: TabsKitTab.ID) {
        guard tabs[id] != nil else { return }
        // Left by the person: drawn at once, however often its card changed before.
        intervals[id] = nil
        stale.insert(id)
        wake()
    }

    /// The memory the stills take, in bytes.
    var bytes: Int {
        stills.values.reduce(0) { total, image in
            guard let cg = image.cgImage else { return total }
            return total + cg.bytesPerRow * cg.height
        }
    }

    /// `stills 50 bytes 31.2 MB scale 1.45 drawn 63 stale 0 blank 0 slowest 12.3 ms`, for the trace.
    var summary: String {
        String(format: "stills %ld bytes %.1f MB scale %.2f drawn %ld stale %ld blank %ld slowest %.1f ms", stills.count,
               Double(bytes) / 1_048_576, layout?.scale ?? 0, renders, stale.count, blankDraws, slowestDraw * 1000)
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

    /// Draws the next stale still that is due; false when none is (a later one waits for its turn).
    private func step() -> Bool {
        let now = CACurrentMediaTime()
        let due = { (id: TabsKitTab.ID) in now - (self.drawnAt[id] ?? 0) >= (self.intervals[id] ?? Self.minInterval) }
        guard !held, let next = order.first(where: { stale.contains($0) && due($0) }) else {
            stopLink()
            if !held, !stale.isEmpty { wakeLater() }
            return false
        }
        draw(next)
        return true
    }

    /// Stale stills drawn too recently: the link starts again once the soonest is due.
    private func wakeLater() {
        retry?.cancel()
        // A redraw cadence for still pictures, not synchronization.
        let now = CACurrentMediaTime()
        let soonest = stale.map { (drawnAt[$0] ?? 0) + (intervals[$0] ?? Self.minInterval) - now }.min() ?? Self.minInterval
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
        let watch = watches[id] ?? TabsKitStillWatch(card, layout: layout.page) { [weak self] in
            // What the card shows changed (its page's snapshot, the Mac's screen, a chat's last
            // turn): drawn again on a later frame.
            guard let self, self.tabs[id] != nil else { return }
            let sinceDrawn = CACurrentMediaTime() - (self.drawnAt[id] ?? 0)
            self.intervals[id] = Self.interval(after: sinceDrawn, current: self.intervals[id] ?? Self.minInterval)
            self.stale.insert(id)
            self.wake()
        }
        watches[id] = watch
        watch.arm()
        let image = TabsKitStill.image(card, layout: layout.page, output: layout.card, scale: layout.scale,
                                       style: layout.dark ? .dark : .light)
        let end = CACurrentMediaTime()
        renders += 1
        drawnAt[id] = end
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

/// A display link's target that holds no strong reference to its owner.
/// The link stops itself when its step has nothing to do, so a store that went away (its screen
/// closed while stills were pending: `self?.step()` is nil) leaves no link firing every frame.
@MainActor private final class LinkTarget: NSObject {
    let step: @MainActor () -> Bool
    init(step: @escaping @MainActor () -> Bool) { self.step = step }
    @objc func frame(_ link: CADisplayLink) { if !step() { link.invalidate() } }
}
#endif
