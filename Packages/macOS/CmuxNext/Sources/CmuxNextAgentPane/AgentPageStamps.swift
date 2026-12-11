public import CmuxNextControl
public import CmuxNextSettings
import Foundation

/// When one chat tab's page got each step of opening, first stamp of each name only: the app asked for
/// the page (`view_requested`), made it (`view_made`), started the webview's load (`webview_load`),
/// the document finished (`page_loaded`), the page's `ready` arrived (`page_ready`) and it painted
/// its first frame (`first_frame`). `agent.chat.perf` and `cmux app chat perf` report them as
/// `stage@ms` from the earliest stamp, so a probe sees where a tab's page time went, and that a page
/// was only asked for late (the cloud-chat-attach probe's ~140 ms of "unavailable").
@MainActor
public final class AgentPageStamps {
    private var stamps: [(name: String, at: ContinuousClock.Instant)] = []

    public init() {}

    /// Stamps `name` at `at` (now), unless it already has a stamp.
    public func mark(_ name: String, at: ContinuousClock.Instant = .now) {
        guard !stamps.contains(where: { $0.name == name }) else { return }
        stamps.append((name, at))
        stamps.sort { $0.at < $1.at }
    }

    /// Takes `other`'s stamps (the ones this has not).
    public func absorb(_ other: AgentPageStamps) {
        for stamp in other.stamps { mark(stamp.name, at: stamp.at) }
    }

    /// `stage@ms` from the earliest stamp, in time order.
    public var log: [String] {
        guard let first = stamps.first?.at else { return [] }
        return stamps.map { stamp in
            let ms = (stamp.at - first).components
            return "\(stamp.name)@\(ms.seconds * 1000 + ms.attoseconds / 1_000_000_000_000_000)"
        }
    }

    public var json: JSONValue { .array(log.map(JSONValue.string)) }
}

/// The stamps of tabs whose page does not exist yet, by tab key: a tab asked for (`tab.focus`, `view(for:)`)
/// before its page is made keeps its stamps here, and the page takes them when it is made.
@MainActor
public final class AgentPageStampBook {
    private var pending: [String: AgentPageStamps] = [:]

    public init() {}

    /// The stamps of `key`'s page (its model's when it has one), made on first ask.
    public func stamps(_ key: String, page: AgentPaneModel?) -> AgentPageStamps {
        if let page { return page.pageStamps }
        if let held = pending[key] { return held }
        let made = AgentPageStamps(); pending[key] = made; return made
    }

    /// `name` stamped for `key`.
    public func mark(_ name: String, _ key: String, page: AgentPaneModel?) { stamps(key, page: page).mark(name) }

    /// The page for `key` was made: it takes what was stamped before it, then `view_made`.
    public func made(_ key: String, page: AgentPaneModel) {
        guard let held = pending.removeValue(forKey: key) else { return }
        held.absorb(page.pageStamps); page.pageStamps = held; held.mark("view_made")
    }

    /// What a tab with no page has stamped (nil: nothing asked).
    public func log(_ key: String) -> [String]? { pending[key]?.log }
}
