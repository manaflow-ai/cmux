import CmuxMobileTransport
import Foundation
#if canImport(CmuxMobileLinkFFI)
import CmuxMobileLinkFFI
#endif

/// Whether a Chief conversation on screen is also read on the link's chat lane
/// (`devswitch.link.chiefFocus` = `on`). Off unless set.
public enum ChiefFocusRouting {
    public static let key = "devswitch.link.chiefFocus"
    public static var isOn: Bool { UserDefaults.standard.string(forKey: key) == "on" }
}

/// The second `chief` channel of a conversation, open only while the conversation is on screen:
/// on the link's chat lane, the rank of the tab on screen (Aziz, 2026-12-13: the tab on screen,
/// "whichever it is", goes ahead of the full list fetch). The conversation's own channel is
/// opened once and stays for as long as the link does, shown or not, and a link channel never
/// changes lanes, so the rank cannot be taken when it opens as a terminal's is. Both channels
/// subscribe to the same events; which one's copy is applied, and in what order, is the Rust
/// `ChiefOrder`'s (cmux-mobile-link-ffi `chief_order.rs`).
public struct ChiefShownChannel: Sendable {
    /// Opens the channel; nil when the link has no chat lane now (a second channel on the main
    /// stream would only carry everything twice).
    let open: @Sendable () async throws -> DaemonClient?
    /// Makes a conversation's event order.
    let order: @Sendable () -> any ChiefEventOrdering

    init(order: @escaping @Sendable () -> any ChiefEventOrdering, open: @escaping @Sendable () async throws -> DaemonClient?) {
        self.open = open
        self.order = order
    }

    /// The shown channel of a conversation on `link`; nil with the routing off, or in a build
    /// without the Rust order.
    public static func on(_ link: any MacLink, routed: Bool = ChiefFocusRouting.isOn) -> ChiefShownChannel? {
        guard routed else { return nil }
        #if canImport(CmuxMobileLinkFFI)
        return ChiefShownChannel(order: { RustChiefOrder() }) { [weak link] in
            guard let link, link.hasChatLane else { return nil }
            return DaemonClient(channel: try await link.openChatChannel(service: ChiefDaemonBackend.service, args: [:]))
        }
        #else
        return nil
        #endif
    }
}

/// What to do with a change event that arrived (the Rust `Step`).
enum ChiefOrderStep: Sendable {
    /// The next one: apply it, then every held one ``ChiefEventOrdering/next(cursor:nowMs:)`` gives.
    case apply
    /// Already applied: the other channel's copy.
    case drop
    /// Ahead of the cursor on the shown channel: keep it until `next` gives it.
    case hold
    /// Events were lost: read the conversation again.
    case resync
}

/// The order of a conversation's change events over its two channels: the Rust `ChiefOrder`
/// (cmux-mobile-link-ffi `chief_order.rs`), where the rules and their tests are. `cursor` is the
/// backend's `rev`; the clock is passed in.
protocol ChiefEventOrdering: Sendable {
    func offer(cursor: UInt64, shown: Bool, rev: UInt64, nowMs: UInt64) -> ChiefOrderStep
    func next(cursor: UInt64, nowMs: UInt64) -> UInt64?
    func overdue(cursor: UInt64, nowMs: UInt64) -> Bool
    var holdLimitMs: UInt64 { get }
}

#if canImport(CmuxMobileLinkFFI)
struct RustChiefOrder: ChiefEventOrdering {
    let order = ChiefOrder()

    func offer(cursor: UInt64, shown: Bool, rev: UInt64, nowMs: UInt64) -> ChiefOrderStep {
        switch order.offer(cursor: cursor, shown: shown, rev: rev, nowMs: nowMs) {
        case .apply: .apply
        case .drop: .drop
        case .hold: .hold
        case .resync: .resync
        }
    }

    func next(cursor: UInt64, nowMs: UInt64) -> UInt64? { order.next(cursor: cursor, nowMs: nowMs) }
    func overdue(cursor: UInt64, nowMs: UInt64) -> Bool { order.overdue(cursor: cursor, nowMs: nowMs) }
    var holdLimitMs: UInt64 { chiefHoldLimitMs() }
}
#endif
