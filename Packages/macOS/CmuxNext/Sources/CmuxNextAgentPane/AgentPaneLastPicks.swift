/// The harness and model picked last (Leo 2026-10-11), for every folder and for the folder each was
/// picked in. The app keeps them because an agent page's own storage ends with the launch (its web
/// view's store is not persistent): the page sends each pick (`newTab.remember`) and the New Tab
/// context carries them back (`lastPicks`).
public nonisolated struct AgentPaneLastPicks: Codable, Sendable, Equatable {
    public nonisolated struct Pick: Codable, Sendable, Equatable {
        public var harness: String
        public var model: String
        /// The level picked with it: only Cloud's pick (``cloud``) carries one, so a Cloud level comes back
        /// with its model. This Mac's level is its acpmux's saved default. nil is encoded as no key.
        public var effort: String?

        public init(harness: String, model: String, effort: String? = nil) {
            self.harness = harness
            self.model = model
            self.effort = effort
        }
    }

    public nonisolated struct FolderPick: Codable, Sendable, Equatable {
        public var folder: String
        public var harness: String
        public var model: String

        public init(folder: String, harness: String, model: String) {
            self.folder = folder
            self.harness = harness
            self.model = model
        }
    }

    /// The folders kept; the oldest pick goes first.
    public static let maxFolders = 50
    /// The harnesses whose last model is kept (``harnesses``); the oldest pick goes first.
    public static let maxHarnesses = 50

    public var global: Pick?
    /// Oldest first.
    public var folders: [FolderPick]
    /// The agent and model last picked for a Cloud machine: Cloud's own bucket, apart from this Mac's
    /// ``global`` and ``folders`` (Austin, 2026-11-27: "We should store a state for the local models and a
    /// different state for the cloud+autocloud"). A page sends it as `newTab.remember` with `place: "cloud"`.
    public var cloud: Pick?
    /// The model last picked on each harness, oldest pick first: leaving a harness and coming back
    /// (Claude Code, then OpenCode, then Claude Code) starts on the model it last ran, and a family
    /// tab opens on the route picked last in it. Absent in a copy saved before it existed.
    public var harnesses: [Pick]
    /// The permission mode last picked for a new chat, per bucket and agent: `cloud` (Cloud and Auto)
    /// and `local` (This Mac), each `harness → mode id` (the page's newChatMode.ts, cmux#57157). The
    /// page's own copy ends with the launch, so a Cloud chat after a relaunch or an update started in
    /// the machine's default (Auto) instead of the person's last pick (Bypass permissions).
    public var newChatModes: [String: [String: String]]?
    /// Where the person last picked to start a new chat (the page's lastNewChatPlace.ts, cmux#46019): This
    /// Mac, Cloud, Auto or another machine. The page's own copy ends with the launch, so Cmd-N after a
    /// relaunch or an update came back on This Mac (and This Mac's folder) instead of the person's Cloud pick.
    public var newChatPlace: NewChatPlace?

    /// `{kind: "local" | "cloud" | "auto"}` or `{kind: "machine", peer}`.
    public nonisolated struct NewChatPlace: Codable, Sendable, Equatable {
        public var kind: String
        /// The machine's name, for `machine` only. nil is encoded as no key.
        public var peer: String?

        public static let kinds: Set<String> = ["local", "cloud", "auto", "machine"]

        public init(kind: String, peer: String? = nil) {
            self.kind = kind
            self.peer = peer
        }

        /// A place from the page; nil for an unknown kind, or a machine with no name (or a name too long).
        public init?(_ value: Any?) {
            guard let object = value as? [String: Any], let kind = object["kind"] as? String,
                  Self.kinds.contains(kind) else { return nil }
            if kind == "machine" {
                guard let peer = object["peer"] as? String, !peer.isEmpty, peer.count <= 256 else { return nil }
                self.init(kind: kind, peer: peer)
            } else {
                self.init(kind: kind)
            }
        }
    }

    public init(global: Pick? = nil, folders: [FolderPick] = [], cloud: Pick? = nil, harnesses: [Pick] = [],
                newChatModes: [String: [String: String]]? = nil, newChatPlace: NewChatPlace? = nil) {
        self.global = global
        self.folders = folders
        self.cloud = cloud
        self.harnesses = harnesses
        self.newChatModes = newChatModes
        self.newChatPlace = newChatPlace
    }

    private enum CodingKeys: String, CodingKey { case global, folders, cloud, harnesses, newChatModes, newChatPlace }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        global = try container.decodeIfPresent(Pick.self, forKey: .global)
        folders = try container.decodeIfPresent([FolderPick].self, forKey: .folders) ?? []
        cloud = try container.decodeIfPresent(Pick.self, forKey: .cloud)
        harnesses = try container.decodeIfPresent([Pick].self, forKey: .harnesses) ?? []
        newChatModes = try container.decodeIfPresent([String: [String: String]].self, forKey: .newChatModes)
        // A place a later build names (an unknown kind) reads as none, never as a failed decode of every pick.
        newChatPlace = (try? container.decodeIfPresent(NewChatPlace.self, forKey: .newChatPlace))
            .flatMap { $0.flatMap { NewChatPlace.kinds.contains($0.kind) ? $0 : nil } }
    }

    /// The agents kept per mode bucket (the page keeps as many).
    public static let maxModeAgents = 32

    /// Records (or, for a forget, drops) `pick`'s mode in its bucket. False when nothing changed.
    public mutating func record(_ pick: AgentPaneRememberedPick.NewChatMode) -> Bool {
        var bucket = newChatModes?[pick.bucket] ?? [:]
        if pick.forget {
            guard bucket[pick.harness] == pick.mode else { return false }
            bucket[pick.harness] = nil
        } else {
            guard bucket[pick.harness] != pick.mode else { return false }
            // A new agent past the cap is not kept; the ones already kept stay.
            guard bucket[pick.harness] != nil || bucket.count < Self.maxModeAgents else { return false }
            bucket[pick.harness] = pick.mode
        }
        var modes = newChatModes ?? [:]
        modes[pick.bucket] = bucket.isEmpty ? nil : bucket
        newChatModes = modes.isEmpty ? nil : modes
        return true
    }

    /// The model a pick of an agent's own default names.
    public static let defaultModel = "default"

    /// The model last picked on `harness`: in `folder` first, then anywhere, then before another
    /// harness was picked.
    public func lastModel(harness: String, folder: String?) -> String? {
        if let folder, let pick = folders.last(where: { $0.folder == folder }), pick.harness == harness {
            return pick.model
        }
        if global?.harness == harness { return global?.model }
        return harnesses.last(where: { $0.harness == harness })?.model
    }

    /// Records `pick` as its harness's own last choice: the newest of ``harnesses``.
    public mutating func recordHarness(_ pick: Pick) {
        harnesses.removeAll { $0.harness == pick.harness }
        harnesses.append(Pick(harness: pick.harness, model: pick.model))
        if harnesses.count > Self.maxHarnesses { harnesses.removeFirst(harnesses.count - Self.maxHarnesses) }
    }

    /// Records `pick` for every folder and for `folder`.
    public mutating func record(_ pick: Pick, folder: String?) {
        global = pick
        recordHarness(pick)
        guard let folder else { return }
        folders.removeAll { $0.folder == folder }
        folders.append(FolderPick(folder: folder, harness: pick.harness, model: pick.model))
        if folders.count > Self.maxFolders { folders.removeFirst(folders.count - Self.maxFolders) }
    }
}

/// What the page asks the app to remember (`newTab.remember`): the agent, and the model picked on it
/// in `folder` when the pick named one.
public nonisolated struct AgentPaneRememberedPick: Sendable, Equatable {
    public var agent: String
    public var model: String?
    public var folder: String?
    /// Integrate a harness was dismissed on the page, for every later page (`harnessHint: "dismissed"`).
    public var dismissesHarnessHint = false
    /// The person picked a project (or kept the page's) and sent a prompt there (`started`): later
    /// New Tab pages default to it (Leo 2026-10-21). Agents', CLI and socket chats never send it.
    public var started: String?
    /// The person started a Cloud chat in this folder of this Mac or GitHub repository (`cloudStarted`,
    /// `github:owner/name`): later pages with Cloud picked default to it (cmux#53226).
    public var cloudStarted: String?
    /// The pick is its harness's own last choice only (`scope: "harness"`, a started chat's): it updates
    /// ``AgentPaneLastPicks/harnesses`` and leaves the New Tab's agent and picks as they were (cmux#74125).
    public var harnessOnly = false
    /// The agent pick is for a Cloud machine (`place: "cloud"`): it is Cloud's last pick
    /// (``AgentPaneLastPicks/cloud``), never this Mac's.
    public var forCloud = false
    /// The level picked with a Cloud pick (`effort`, with `place: "cloud"`); nil keeps the level last
    /// picked on the same agent.
    public var effort: String?
    /// A permission mode picked (or one the agent refused, `forget`) for a new chat (`newChatMode`):
    /// the mode the next new chat in its bucket starts in (``AgentPaneLastPicks/newChatModes``).
    public var newChatMode: NewChatMode?
    /// Where a new chat was picked to start (`newChatPlace`): the next new chat's place
    /// (``AgentPaneLastPicks/newChatPlace``).
    public var newChatPlace: AgentPaneLastPicks.NewChatPlace?

    public nonisolated struct NewChatMode: Sendable, Equatable {
        /// `cloud` (Cloud and Auto) or `local` (This Mac).
        public var bucket: String
        public var harness: String
        public var mode: String
        /// Drop `mode` if it is the bucket's pick for `harness` (a start the agent refused it for).
        public var forget = false

        public static let buckets: Set<String> = ["cloud", "local"]

        public init(bucket: String, harness: String, mode: String, forget: Bool = false) {
            self.bucket = bucket
            self.harness = harness
            self.mode = mode
            self.forget = forget
        }

        /// `{bucket, harness, mode, forget?}` from the page; nil for anything else.
        public init?(_ value: Any?) {
            guard let object = value as? [String: Any],
                  let bucket = object["bucket"] as? String, Self.buckets.contains(bucket),
                  let harness = object["harness"] as? String, !harness.isEmpty, harness.count <= 128,
                  let mode = object["mode"] as? String, !mode.isEmpty, mode.count <= 128 else { return nil }
            self.init(bucket: bucket, harness: harness, mode: mode, forget: object["forget"] as? Bool == true)
        }
    }

    /// A folder (absolute) or a GitHub repository (`github:owner/name`), at most 4096 characters.
    public static func isCloudPick(_ value: String) -> Bool {
        guard value.count <= 4096 else { return false }
        if value.hasPrefix("/") { return true }
        return value.range(of: #"^github:[^/\s]+/[^/\s]+$"#, options: .regularExpression) != nil
    }

    public init(agent: String, model: String? = nil, folder: String? = nil) {
        self.agent = agent
        self.model = model
        self.folder = folder
    }
}
