public import CmuxNextDaemon
public import Foundation

/// What the chat tabs of the last launch read as: each shown chat's title, names and own icon
/// (``AgentTurnStateStore``'s facts) and its harness's icon (``HarnessIcons``). The app keeps it at quit
/// and lays it into the store and the icon book before the next launch's first frame, so a relaunch draws
/// "rj long turn" with its harness mark at once instead of the workspace's name and the plain chat glyph
/// until acpmux answers. The live watch then writes only what differs (``AgentTurnStateStore`` writes a
/// fact only when it changed), so an unchanged chat draws once.
///
/// Leo, 2026-11-28: "first frame is good, second frame ruins it, then the settled frame is the same as
/// the first frame so you shouldnt have torn down during second frame."
/// (cmuxterm-hq docs/handbook/first-render-reads-an-uncached-input.md: keep the last real value where the
/// next launch reads it synchronously.)
public nonisolated struct KeptChatFaces: Equatable, Sendable {
    public static let schemaVersion = 1
    /// The most faces kept: every chat tab of a large session fits.
    public static let maximumFaces = 4_000
    /// The most bytes the harness icons take: a profile's image icon is a file's bytes.
    public static let maximumIconBytes = 1_000_000

    /// One chat's facts, as the store held them at quit.
    public struct Face: Equatable, Sendable {
        public var session: String
        public var title: String?
        public var generatedTitle: String?
        public var sessionName: String?
        public var identity: AgentSessionIdentity?
        /// The watch that wrote it (``AgentTurnStateStore/localSource`` or a mirrored acpmux's host): only that
        /// watch's page drops it again.
        public var source: String

        public init(session: String, title: String? = nil, generatedTitle: String? = nil, sessionName: String? = nil,
                    identity: AgentSessionIdentity? = nil, source: String = AgentTurnStateStore.localSource) {
            self.session = session
            self.source = source
            self.title = title
            self.generatedTitle = generatedTitle
            self.sessionName = sessionName
            self.identity = identity
        }

        var isBlank: Bool { title == nil && generatedTitle == nil && sessionName == nil && identity == nil }
    }

    /// The store's ``AgentTurnStateStore/localHost`` (this Mac's acpmux install): a chat tab's ref names it.
    public var localHost: String?
    /// The store's ``AgentTurnStateStore/mirroredHosts`` (the Chief home's acpmux).
    public var mirroredHosts: [String]
    public var faces: [Face]
    /// The icon of each harness the kept chats run.
    public var harnessIcons: [String: HarnessIconSpec]
    /// The New Agent Chat buttons' harnesses (``HarnessIcons/newChatTrio``), drawn before acpmux's first reply.
    public var newChatTrio: [String]?

    public init(localHost: String? = nil, mirroredHosts: [String] = [], faces: [Face] = [], harnessIcons: [String: HarnessIconSpec] = [:],
                newChatTrio: [String]? = nil) {
        self.localHost = localHost
        self.mirroredHosts = mirroredHosts
        self.faces = faces
        self.harnessIcons = harnessIcons
        self.newChatTrio = newChatTrio
    }

    public var isEmpty: Bool { faces.isEmpty && harnessIcons.isEmpty && newChatTrio == nil }

    // MARK: JSON

    /// The file's bytes.
    public func encoded() throws -> Data {
        var object: [String: Any] = ["schema": Self.schemaVersion, "mirroredHosts": mirroredHosts]
        if let localHost { object["localHost"] = localHost }
        object["faces"] = faces.map { face -> [String: Any] in
            var row: [String: Any] = ["session": face.session, "source": face.source]
            if let title = face.title { row["title"] = title }
            if let generated = face.generatedTitle { row["generatedTitle"] = generated }
            if let name = face.sessionName { row["sessionName"] = name }
            if let identity = face.identity {
                var who: [String: Any] = ["formerNames": identity.formerNames]
                if let name = identity.displayName { who["displayName"] = name }
                if let icon = identity.icon { who["icon"] = icon.json }
                row["identity"] = who
            }
            return row
        }
        object["harnessIcons"] = harnessIcons.mapValues(\.json)
        if let newChatTrio { object["newChatTrio"] = newChatTrio }
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    /// A file's faces; nil for bytes that are not this schema's.
    public init?(data: Data) {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              object["schema"] as? Int == Self.schemaVersion else { return nil }
        localHost = object["localHost"] as? String
        mirroredHosts = (object["mirroredHosts"] as? [Any] ?? []).compactMap { $0 as? String }
        faces = (object["faces"] as? [Any] ?? []).prefix(Self.maximumFaces).compactMap { value -> Face? in
            guard let row = value as? [String: Any], let session = row["session"] as? String, !session.isEmpty else { return nil }
            let identity = (row["identity"] as? [String: Any]).map { who in
                AgentSessionIdentity(displayName: who["displayName"] as? String,
                                     formerNames: (who["formerNames"] as? [Any] ?? []).compactMap { $0 as? String },
                                     icon: HarnessIconSpec(json: who["icon"]))
            }
            let face = Face(session: session, title: row["title"] as? String, generatedTitle: row["generatedTitle"] as? String,
                            sessionName: row["sessionName"] as? String, identity: identity == AgentSessionIdentity() ? nil : identity,
                            source: row["source"] as? String ?? AgentTurnStateStore.localSource)
            return face.isBlank ? nil : face
        }
        harnessIcons = (object["harnessIcons"] as? [String: Any] ?? [:]).compactMapValues { HarnessIconSpec(json: $0) }
        newChatTrio = (object["newChatTrio"] as? [Any]).map { $0.prefix(3).compactMap { $0 as? String } }
    }
}

extension AgentTurnStateStore {
    /// The faces of `sessions` (the chats the windows' tabs show) as this store holds them, with the icons of
    /// `harnesses` in `icons`: what ``KeptChatFaces`` keeps at quit. A session with no fact is left out; image
    /// icons stop at ``KeptChatFaces/maximumIconBytes``.
    public func keptFaces(sessions: [String], harnesses: Set<String>, icons: HarnessIcons) -> KeptChatFaces {
        var seen = Set<String>()
        var faces: [KeptChatFaces.Face] = []
        for id in sessions where seen.insert(id).inserted {
            guard faces.count < KeptChatFaces.maximumFaces, let record = self.sessions[id] else { continue }
            let face = KeptChatFaces.Face(session: id, title: record.title, generatedTitle: record.generatedTitle,
                                          sessionName: record.sessionName, identity: record.identity, source: record.source)
            if !face.isBlank { faces.append(face) }
        }
        var kept: [String: HarnessIconSpec] = [:]
        var bytes = 0
        // The New Agent Chat buttons' harnesses keep their icons too: a custom one draws in the first frame.
        for harness in harnesses.union(icons.newChatTrio ?? []).sorted() {
            guard let spec = icons.specs[harness], bytes + spec.keptBytes <= KeptChatFaces.maximumIconBytes else { continue }
            bytes += spec.keptBytes
            kept[harness] = spec
        }
        return KeptChatFaces(localHost: localHost, mirroredHosts: mirroredHosts.sorted(), faces: faces, harnessIcons: kept,
                             newChatTrio: icons.newChatTrio)
    }

    /// Lays the last launch's faces in before the watch's first page: each chat with no record yet reads its
    /// kept title, names and icon now. The watch's page then writes only what differs, and drops a kept chat
    /// its list no longer has (``replace(states:lastMessages:muted:titles:generatedTitles:sessionNames:identities:details:source:peers:keeping:keepingPeers:)``).
    /// Once the watch is up this does nothing: its facts are newer.
    public func seed(_ kept: KeptChatFaces) {
        guard !watching, !kept.faces.isEmpty else { return }
        if localHost == nil, let host = kept.localHost { localHost = host }
        for host in kept.mirroredHosts where !mirroredHosts.contains(host) { mirroredHosts.insert(host) }
        for face in kept.faces where self.sessions[face.session] == nil {
            let record = record(face.session)
            record.source = face.source
            record.title = face.title
            record.generatedTitle = face.generatedTitle
            record.sessionName = face.sessionName
            record.identity = face.identity
        }
    }
}
