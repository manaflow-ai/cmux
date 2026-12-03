import CoreGraphics
import Foundation

/// The strip entries whose live pages stay mounted (`TabsKitToolbarStyle.pagedTabs`): the active
/// one, one on each side, both pages the strip is between while it moves, and a tapped chip's
/// target. A tab slides in as its own live page, laid out before it shows, so landing on it
/// changes nothing on screen (Aziz, 2026-12-01: "the tab content shouldn't shift when i scroll
/// to it").
enum StripLivePages {
    static func indices(count: Int, active: Int, position: CGFloat? = nil, target: Int? = nil) -> [Int] {
        guard count > 0 else { return [] }
        var pages: Set<Int> = [active - 1, active, active + 1]
        if let position, position.isFinite {
            pages.insert(Int(position.rounded(.down)))
            pages.insert(Int(position.rounded(.up)))
        }
        if let target { pages.insert(target) }
        return pages.filter { (0..<count).contains($0) }.sorted()
    }
}

/// What each landing of the strip found (DEBUG probe, `-cmux-strip-probe`): was the page it
/// landed on already a live page when the swipe began, and how long after the release it
/// could be used. A tab whose live page is built only at the landing replaces the picture it
/// slid in as, and that swap is the shift.
struct StripLandingLog: Equatable, Sendable {
    /// The live-page key of the New Tab page.
    static let newTabKey = "tabs.newTabPage"

    struct Landing: Codable, Equatable, Sendable {
        var id: String
        var liveBeforeSwipe: Bool
        var newTab: Bool
        /// From the release to the page being usable (the landed tab's page, or New Tab's page;
        /// before New Tab had a page of its own, the tab it made).
        var usableMs: Double?
    }

    private(set) var landings: [Landing] = []
    private(set) var live: Set<String> = []
    private var liveAtSwipeStart: Set<String>?
    private var releasedAt: Double?
    /// A landing on New Tab with no page of its own: it waits for the tab it made.
    private var waitingNewTab: (releasedAt: Double?, liveBefore: Bool)?

    mutating func mounted(_ id: String) { live.insert(id) }
    mutating func unmounted(_ id: String) { live.remove(id) }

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

    /// The strip came to rest on New Tab. With a page of its own (`newTabKey` live) it is usable
    /// now; without one, once the tab it made opens (`newTabOpened`).
    mutating func landedOnNewTab(at time: Double) {
        let before = liveAtSwipeStart?.contains(Self.newTabKey) ?? false
        if live.contains(Self.newTabKey) {
            landings.append(Landing(id: Self.newTabKey, liveBeforeSwipe: before, newTab: true,
                                    usableMs: releasedAt.map { (time - $0) * 1000 }))
        } else {
            waitingNewTab = (releasedAt, before)
        }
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
        struct Out: Codable { var landings: [Landing]; var live: [String] }
        let data = (try? encoder.encode(Out(landings: landings, live: live.sorted()))) ?? Data()
        return String(data: data, encoding: .utf8) ?? "{}"
    }
}
