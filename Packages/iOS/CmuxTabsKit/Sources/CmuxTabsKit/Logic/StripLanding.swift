import CoreGraphics
import Foundation

/// The strip entries whose live pages stay mounted (`TabsKitToolbarStyle.pagedTabs`): the active
/// one, one on each side, both pages the strip is between while it moves, and a tapped chip's
/// target. A tab slides in as its own live page, laid out before it shows, so landing on it
/// changes nothing on screen (Aziz, 2026-12-01: "the tab content shouldn't shift when i scroll
/// to it").
///
/// `sides` is how many of the two pages beside the active one are mounted while the strip rests:
/// 0 right after the page opened, then the next tab, then the previous one (`StripNeighbourWake`).
/// A page the strip moves toward, or a tapped chip's, is mounted whatever `sides` says.
enum StripLivePages {
    static func indices(count: Int, active: Int, position: CGFloat? = nil, target: Int? = nil, sides: Int = 2) -> [Int] {
        guard count > 0 else { return [] }
        var pages: Set<Int> = [active]
        if sides >= 1 { pages.insert(active + 1) }
        if sides >= 2 { pages.insert(active - 1) }
        if let position, position.isFinite {
            pages.insert(Int(position.rounded(.down)))
            pages.insert(Int(position.rounded(.up)))
        }
        if let target { pages.insert(target) }
        return pages.filter { (0..<count).contains($0) }.sorted()
    }
}

/// When the pages beside the active one mount after it opens. Each is a whole live page (an agent's
/// transcript and composer, a terminal's hosting views and Ghostty surface), built on the main
/// thread; mounted with the page that opens, they were about 100 ms of every workspace open's first
/// frame (2026-12-04 hang tour: 120-330 ms blocked per agent tab open, 55-215 ms with them off). They
/// now wait until the open has settled, then come one per frame.
enum StripNeighbourWake {
    /// From the page settling (the push or zoom done) to the first side page.
    static let delay: Duration = .milliseconds(600)
    /// Between the two side pages, so they never build in the same frame.
    static let spacing: Duration = .milliseconds(50)

    /// Raises `sides` from 0 to 2 on the schedule above, unless cancelled (the page left, or the
    /// grid opened); `set` applies each step.
    @MainActor static func run(_ set: @MainActor (Int) -> Void, sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) async {
        set(0)
        do { try await sleep(delay) } catch { return }
        set(1)
        do { try await sleep(spacing) } catch { return }
        set(2)
    }
}

/// Whether a live page beside the active one is off screen (`TabsKitContentContext.isOffScreen`):
/// nothing of it is drawn and nothing can bring it on screen before this changes. While the row
/// moves (a swipe, a quick slide, a strip tap) it may show, so never then. While the page zooms or
/// the grid shows, the row is not drawn at all, whatever `tabs.hiddenPause` says: a streaming chat
/// beside the page went on reloading and laying out its list from the pinch through the grid until
/// the Done zoom landed, about 19 ms of every second of the zoom's frames on the bench's S fixture
/// (Time Profiler, 2026-12-21).
enum NeighbourPageVisibility {
    static func isOffScreen(phase: TabZoomState.Phase, pausesHiddenPages: Bool, rowMoving: Bool) -> Bool {
        !rowMoving && (pausesHiddenPages || phase != .page)
    }
}

/// What each landing of the strip found (DEBUG probe, `-cmux-strip-probe`): was the page it
/// landed on already a live page when the swipe began, and how long after the release it
/// could be used. A tab whose live page is built only at the landing replaces the picture it
/// slid in as, and that swap is the shift.
struct StripLandingLog: Sendable {
    /// The id a landing on the New Tab chip's menu is logged under.
    static let newTabKey = "tabs.newTabMenu"

    struct Landing: Codable, Equatable, Sendable {
        var id: String
        var liveBeforeSwipe: Bool
        var newTab: Bool
        /// From the release to the page being usable (the landed tab's page, or the New Tab
        /// chip's menu; with no menu, the tab the chip made).
        var usableMs: Double?
    }

    private(set) var landings: [Landing] = []

    /// A kind picked in the New Tab menu, and what followed: the tab it opened, when its page was
    /// on screen, and when the backend's tab took that tab's views over (`TabsKitTab.viewID`).
    struct Pick: Codable, Equatable, Sendable {
        var option: String
        var from: String?
        var pickedAt: Double
        /// The tab it opened (its id then; a local id when it opened before the backend made it).
        var opened: String?
        /// From the pick to the opened tab active, and to its page mounted.
        var activeMs: Double?
        var mountedMs: Double?
        /// The backend's tab that took the opened tab's views over, and when.
        var bound: String?
        var boundMs: Double?
        /// The opened tab's page left the screen after it opened (rebuilt): the bind moved something.
        var pageRebuilt = false
    }
    private(set) var picks: [Pick] = []
    private(set) var live: Set<String> = []
    private var liveAtSwipeStart: Set<String>?
    private var releasedAt: Double?
    /// A landing on New Tab with no page of its own: it waits for the tab it made.
    private var waitingNewTab: (releasedAt: Double?, liveBefore: Bool)?

    mutating func mounted(_ id: String, at time: Double = 0) {
        live.insert(id)
        if let i = picks.indices.last, picks[i].opened == id, picks[i].mountedMs == nil {
            picks[i].mountedMs = (time - picks[i].pickedAt) * 1000
        }
    }
    mutating func unmounted(_ id: String) {
        live.remove(id)
        if let i = picks.indices.last, picks[i].opened == id { picks[i].pageRebuilt = true }
    }

    /// A kind was picked in the New Tab menu over tab `from`.
    mutating func newTabPicked(_ option: String, from: String?, at time: Double) {
        picks.append(Pick(option: option, from: from, pickedAt: time))
    }

    /// Tab `id` became active. `viewID`: its views' identity; a tab that took over the views of
    /// the tab a pick opened is that pick's bind.
    mutating func activated(_ id: String, viewID: String, at time: Double) {
        guard let i = picks.indices.last else { return }
        if picks[i].opened == nil, id != picks[i].from {
            picks[i].opened = id
            picks[i].activeMs = (time - picks[i].pickedAt) * 1000
            // Its page was already up (a live neighbour, or built in this same update).
            if live.contains(id) { picks[i].mountedMs = picks[i].activeMs }
        } else if let opened = picks[i].opened, picks[i].bound == nil, id != opened, viewID == opened {
            picks[i].bound = id
            picks[i].boundMs = (time - picks[i].pickedAt) * 1000
        }
    }

    /// The strip started to move (a drag) or to slide to a tapped chip.
    mutating func swipeBegan() {
        if liveAtSwipeStart == nil { liveAtSwipeStart = live }
    }

    mutating func released(at time: Double) {
        swipeBegan()
        releasedAt = time
    }

    /// The strip came to rest on tab `id`.
    mutating func landed(id: String, at time: Double) {
        landings.append(Landing(id: id, liveBeforeSwipe: liveAtSwipeStart?.contains(id) ?? false, newTab: false,
                                usableMs: releasedAt.map { (time - $0) * 1000 }))
        end()
    }

    /// The strip came to rest on New Tab with no menu (`TabsKitDevSwitch.newTabMenuKey` off): it
    /// waits for the tab the chip made (`newTabOpened`).
    mutating func landedOnNewTab(at time: Double) {
        waitingNewTab = (releasedAt, false)
        end()
    }

    /// The strip came to rest on the New Tab chip and its menu showed. `kept` is the tab on screen:
    /// it stays put under the menu, so the landing counts as live when that tab's page was live
    /// when the swipe began (nothing on screen was built for the landing).
    mutating func newTabMenuShown(keeping kept: String?, at time: Double) {
        let before = kept.map { liveAtSwipeStart?.contains($0) ?? live.contains($0) } ?? false
        landings.append(Landing(id: Self.newTabKey, liveBeforeSwipe: before, newTab: true,
                                usableMs: releasedAt.map { (time - $0) * 1000 }))
        end()
    }

    /// A tab became active after a landing on New Tab that had no page of its own.
    mutating func newTabOpened(id: String, at time: Double) {
        guard let waiting = waitingNewTab else { return }
        waitingNewTab = nil
        landings.append(Landing(id: id, liveBeforeSwipe: waiting.liveBefore, newTab: true,
                                usableMs: waiting.releasedAt.map { (time - $0) * 1000 }))
    }

    /// The strip went back to rest where it started (a short drag), or the swipe was dropped.
    mutating func cancelled() { end() }

    private mutating func end() {
        liveAtSwipeStart = nil
        releasedAt = nil
    }

    var json: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        struct Out: Codable { var landings: [Landing]; var live: [String]; var picks: [Pick] }
        let data = (try? encoder.encode(Out(landings: landings, live: live.sorted(), picks: picks))) ?? Data()
        return String(data: data, encoding: .utf8) ?? "{}"
    }
}
