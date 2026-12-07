import CmuxNextActions

/// Remembers which Cloud ids TeamDO takes (`DeepLink.isCloudVM`, `isCloudSessionID`). Each check is a JSON round trip
/// through the Rust FFI, and ``CloudTeamPublisher`` checks a Cloud chat's ids on the main thread each time it
/// reads that chat (it once read every chat at each change: a 2.9 s main-thread hang, cmuxterm-hq#40718). The answer
/// is a pure function of the id, so the publisher keeps it here, owned by the publisher instead of a process-wide
/// cache. Bounded: past the limit it starts over.
struct CloudTeamIDCheck {
    private var vms: [String: Bool] = [:]
    private var sessions: [String: Bool] = [:]
    private let limit: Int

    init(limit: Int = 4_096) { self.limit = limit }

    mutating func isVM(_ text: String) -> Bool { Self.memo(&vms, text, limit, DeepLink.isCloudVM) }
    mutating func isSession(_ text: String) -> Bool { Self.memo(&sessions, text, limit, DeepLink.isCloudSessionID) }

    var count: Int { vms.count + sessions.count }

    private static func memo(_ known: inout [String: Bool], _ text: String, _ limit: Int,
                             _ check: (String) -> Bool) -> Bool {
        if let answer = known[text] { return answer }
        if known.count >= limit { known.removeAll(keepingCapacity: true) }
        let answer = check(text)
        known[text] = answer
        return answer
    }
}
