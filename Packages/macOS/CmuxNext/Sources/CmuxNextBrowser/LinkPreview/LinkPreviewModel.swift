import Foundation

/// When a Shift-hover link preview shows (CMUX-2260): hold Shift over a link and, once the pointer
/// rested on it ``outlineDelay``, a card shows where it is with the link's address; at
/// ``readDelay`` the card loads the page. A pointer passing over links with or without Shift asks
/// for nothing: no request goes out before the read. Moving to another link, or letting Shift go,
/// starts over. Pure: the coordinator feeds it the hovered link, Shift and the time, and schedules
/// one wake at ``nextChange(at:)``.
nonisolated struct LinkPreviewModel: Equatable, Sendable {
    static let outlineDelay: Duration = .milliseconds(130)
    static let readDelay: Duration = .milliseconds(430)

    enum Phase: Equatable, Sendable {
        /// Nothing shows (no link, no Shift, or not rested long enough).
        case none
        /// The card shows the link's address, without the page.
        case outline(URL)
        /// The card loads and shows the page.
        case read(URL)
    }

    private(set) var link: URL?
    private(set) var shift = false
    /// When the pointer started resting on `link` with Shift down.
    private var since: ContinuousClock.Instant?

    /// The pointer is over `address` (nil: over no link) at `now`. Only an http or https address previews.
    mutating func hover(_ address: String?, at now: ContinuousClock.Instant) {
        let url = address.flatMap { URL(string: $0) }.flatMap { ["http", "https"].contains($0.scheme?.lowercased() ?? "") ? $0 : nil }
        guard url != link else { return }
        link = url
        restart(at: now)
    }

    /// Shift went down or up at `now`.
    mutating func shift(_ down: Bool, at now: ContinuousClock.Instant) {
        guard down != shift else { return }
        shift = down
        restart(at: now)
    }

    private mutating func restart(at now: ContinuousClock.Instant) {
        since = link != nil && shift ? now : nil
    }

    func phase(at now: ContinuousClock.Instant) -> Phase {
        guard let link, let since else { return .none }
        let rested = since.duration(to: now)
        return rested >= Self.readDelay ? .read(link) : rested >= Self.outlineDelay ? .outline(link) : .none
    }

    /// When the phase changes next by itself (the outline, then the read); nil when it no longer will.
    func nextChange(at now: ContinuousClock.Instant) -> ContinuousClock.Instant? {
        guard link != nil, let since else { return nil }
        return [since.advanced(by: Self.outlineDelay), since.advanced(by: Self.readDelay)].first { $0 > now }
    }
}
