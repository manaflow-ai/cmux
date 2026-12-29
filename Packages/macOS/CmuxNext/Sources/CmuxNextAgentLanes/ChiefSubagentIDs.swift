public import CmuxNextAgentActivity
public import CmuxNextDaemon

/// The short id (`a612`) a Chief knows each subagent's workspace by, so Cmd-P finds the
/// workspace when the person types the id the Chief gave them (Lawrence 2026-10-23, msg 11943).
///
/// The Chief stores the id with the subagent's acpmux session: it names the session
/// `optchat-sub-<home id>-a<N>` (optchat-chief `subagents.rs`) and opens the workspace with that
/// session's chat tab, so the chat tab links the workspace to its id, for workspaces made before
/// this lookup existed as well. An older Chief also put the id in front of the workspace name
/// (`a345 · task`), which still names it when its session is gone.
@MainActor
public struct ChiefSubagentIDs {
    /// The acpmux lane of a session id, from the Chief's watch or this Mac's.
    private let lane: @MainActor (String) -> AgentActivityLane?

    public init(lane: @escaping @MainActor (String) -> AgentActivityLane?) {
        self.lane = lane
    }

    /// Fixed lanes, keyed by session id (tests).
    public init(lanes: [String: AgentActivityLane]) {
        self.init { lanes[$0] }
    }

    /// The app's watches: the Chief home's acpmux, where Chiefs run their subagents, then this Mac's.
    public static var live: ChiefSubagentIDs {
        ChiefSubagentIDs { AgentLaneStore.chief.lane($0) ?? AgentLaneStore.shared.lane($0) }
    }

    /// The subagent id of the workspace named `name` whose agent chat tabs show `chats`, else nil.
    public func id(name: String, chats: [AgentSessionRef]) -> String? {
        for chat in chats {
            if let session = chat.session, let lane = lane(session), let id = Self.id(sessionName: lane.name) { return id }
        }
        return Self.id(workspaceName: name)
    }

    /// The `a<N>` of a Chief subagent's session name (`optchat-sub-<home id>-a<N>`, `-<m>` after it
    /// when acpmux deduped the name, `<peer>/` before it for a peer's session), else nil.
    public static func id(sessionName: String) -> String? {
        var copy = sessionName
        let fast: String?? = copy.withUTF8 { bytes in
            let n = bytes.count
            // Match `sessionName.split(separator: "/").last ?? sessionName` (omits empty subsequences).
            var bareEnd = n
            while bareEnd > 0, bytes[bareEnd - 1] == 0x2F { bareEnd -= 1 }
            var bareStart = 0
            if bareEnd == 0 {
                bareEnd = n
            } else {
                var slash = bareEnd
                while slash > 0, bytes[slash - 1] != 0x2F { slash -= 1 }
                bareStart = slash
            }
            var i = bareStart
            @inline(__always)
            func nextSeg() -> (Int, Int)? {
                while i < bareEnd, bytes[i] == 0x2D { i += 1 }
                guard i < bareEnd else { return nil }
                let s = i
                while i < bareEnd, bytes[i] != 0x2D { i += 1 }
                return (s, i)
            }
            guard let (s0, e0) = nextSeg(), e0 - s0 == 7,
                  bytes[s0] == 0x6F, bytes[s0 + 1] == 0x70, bytes[s0 + 2] == 0x74,
                  bytes[s0 + 3] == 0x63, bytes[s0 + 4] == 0x68, bytes[s0 + 5] == 0x61, bytes[s0 + 6] == 0x74 else { return .some(nil) }
            guard let (s1, e1) = nextSeg(), e1 - s1 == 3,
                  bytes[s1] == 0x73, bytes[s1 + 1] == 0x75, bytes[s1 + 2] == 0x62 else { return .some(nil) }
            guard nextSeg() != nil, let (s3, e3) = nextSeg() else { return .some(nil) }
            guard e3 - s3 > 1, bytes[s3] == 0x61 else { return .some(nil) }
            for k in (s3 + 1)..<e3 {
                let b = bytes[k]
                if b >= 0x80 { return nil }
                if b < 0x30 || b > 0x39 { return .some(nil) }
            }
            return .some(String(decoding: bytes[s3..<e3], as: UTF8.self))
        }
        if let fast { return fast }
        let bare = sessionName.split(separator: "/").last.map(String.init) ?? sessionName
        let parts = bare.split(separator: "-")
        guard parts.count > 3, parts[0] == "optchat", parts[1] == "sub" else { return nil }
        return handle(parts[3])
    }

    /// The `a<N>` an older Chief put in front of a subagent's workspace name (`a345 · task`), else nil.
    public static func id(workspaceName: String) -> String? {
        var copy = workspaceName
        let fast: String?? = copy.withUTF8 { bytes in
            let n = bytes.count
            var i = 0
            while i < n, bytes[i] == 0x20 || (bytes[i] >= 0x09 && bytes[i] <= 0x0D) { i += 1 }
            guard i < n else { return .some(nil) }
            if bytes[i] >= 0x80 { return nil }
            guard bytes[i] == 0x61 else { return .some(nil) }
            let start = i
            i += 1
            while i < n, bytes[i] >= 0x30 && bytes[i] <= 0x39 { i += 1 }
            guard i > start + 1 else { return .some(nil) }
            if i < n && bytes[i] >= 0x80 { return nil }
            // Must be immediately followed by " · " (0x20, 0xC2, 0xB7, 0x20).
            guard i + 4 <= n,
                  bytes[i] == 0x20, bytes[i + 1] == 0xC2, bytes[i + 2] == 0xB7, bytes[i + 3] == 0x20 else { return .some(nil) }
            return .some(String(decoding: bytes[start..<i], as: UTF8.self))
        }
        if let fast { return fast }
        let name = workspaceName.drop(while: \.isWhitespace)
        guard let dot = name.range(of: " · ") else { return nil }
        return handle(name[..<dot.lowerBound])
    }

    /// `text` when it is `a` and digits.
    private static func handle(_ text: Substring) -> String? {
        guard text.count > 1, text.first == "a", text.dropFirst().allSatisfy({ ("0"..."9").contains($0) }) else { return nil }
        return String(text)
    }
}
