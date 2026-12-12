import AppKit
import CmuxNextPages

/// What the New Tab spare pool's queue did, in order, for `debug.new_tab state` (`events`): each page parked (`made`,
/// or a closed one taken back: `recycled`), each handout (`taken`), each ask that found no page (`dry`, or
/// `none serves` for a chat's open), each closed page the pool refused (`refused: <why>`, which then closes in the
/// close's own turn), each made page's first paint (`painted`) and each drop, with the uptime it happened at and the
/// pages left in the queue.
///
/// A bench reads from it how long after a handout the next page was parked and painted, whether a close took the
/// closed page back, and which asks found the queue empty: the three things a Cmd-T that shows an empty page turns on.
///
/// ```swift
/// var slot = AgentPaneSpareSlot<Page>()
/// _ = slot.take()            // "dry@81234567:0"
/// slot.parked(page)          // "made@81235012:1"
/// ```
public nonisolated struct AgentPaneSpareJournal: Sendable {
    /// How many events are kept (the newest).
    public static let limit = 128
    /// The events kept as `kind@uptime-ms:left`, the oldest first.
    public private(set) var lines: [String] = []
    /// Every event since launch, also the ones no longer kept.
    public private(set) var total = 0

    public init() {}

    mutating func note(_ kind: String, left: Int) {
        total += 1
        lines.append("\(kind)@\(Int(ProcessInfo.processInfo.systemUptime * 1000)):\(left)")
        if lines.count > Self.limit { lines.removeFirst(lines.count - Self.limit) }
    }
}

extension AgentPaneView {
    /// A spare's state for `debug.new_tab state` (`spares[].facts`), each 0 or 1 but the sizes: whether it answered its
    /// handshake, painted and has its client; whether it is a Chromium page and whether Chromium was last told to show
    /// it (a parked page is told so only for the frames it draws out of sight); the size it waits at.
    public var spareFacts: [String: Double] {
        ["handshake": model.hasHandshake ? 1 : 0, "painted": model.hasPainted ? 1 : 0, "client_ready": model.clientReady ? 1 : 0,
         "chromium": page?.chromiumReportedVisible == nil ? 0 : 1, "chromium_shows": page?.chromiumShows == true ? 1 : 0,
         "hidden": isHidden ? 1 : 0, "width": Double(frame.width), "height": Double(frame.height)]
    }
}
