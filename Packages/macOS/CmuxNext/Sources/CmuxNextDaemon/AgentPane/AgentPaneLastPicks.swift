import Foundation

/// The harness and model picked last (Leo 2026-10-11), for every folder and for the folder each was
/// picked in. The app keeps them because an agent page's own storage ends with the launch (its web
/// view's store is not persistent): the page sends each pick (`newTab.remember`) and the New Tab
/// context carries them back (`lastPicks`).
public nonisolated struct AgentPaneLastPicks: Codable, Sendable, Equatable {
    private static let addedRepoFullNameRegex = try? NSRegularExpression(pattern: #"^[^/\s]+/[^/\s]+$"#)

    package static func isValidRepoFullName(_ value: String, startOffset: Int = 0) -> Bool {
        var value = value
        let fast: Bool? = value.withUTF8 { bytes -> Bool? in
            var slice = bytes.dropFirst(startOffset)
            if slice.last == 0x0A { slice = slice.dropLast() } // ICU '$' matches before a single trailing '\n'
            guard slice.count >= 3 else { return false }
            var slash = -1
            var offset = 0
            for b in slice {
                if b >= 0x80 { return nil }
                if b == 0x2F {
                    if slash >= 0 { return false }
                    slash = offset
                } else if b == 0x20 || (b >= 0x09 && b <= 0x0D) {
                    return false
                }
                offset += 1
            }
            return slash > 0 && slash + 1 < offset
        }
        if let fast { return fast }
        let slice = startOffset == 0 ? value : String(value.dropFirst(startOffset))
        return addedRepoFullNameRegex?.firstMatch(in: slice, range: NSRange(slice.startIndex..., in: slice)) != nil
    }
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
    /// The GitHub repositories the person added as a project (Add project… → GitHub) or picked again, newest
    /// first: the folder menu's recent list holds them (the page's addedRepos.ts, cmux#53226). The page's own copy
    /// ends with the launch, so a repository added before a relaunch or an update was gone from the menu.
    public var addedRepos: [AddedRepo]?

    /// A GitHub repository added as a project: `owner/name`, whether it is private, and when it was last
    /// added or picked (page milliseconds since 1970).
    public nonisolated struct AddedRepo: Codable, Sendable, Equatable {
        public var fullName: String
        public var isPrivate: Bool
        public var at: Double

        public init(fullName: String, isPrivate: Bool, at: Double) {
            self.fullName = fullName
            self.isPrivate = isPrivate
            self.at = at
        }

        private enum CodingKeys: String, CodingKey {
            case fullName
            case isPrivate = "private"
            case at
        }

        /// `{fullName, private, at}` from the page; nil for anything else.
        public init?(_ value: Any?) {
            guard let object: [String: Any] = value as? [String: Any],
                  let fullName = object["fullName"] as? String, fullName.count <= 256,
                  AgentPaneLastPicks.isValidRepoFullName(fullName),
                  let at = (object["at"] as? NSNumber)?.doubleValue, at.isFinite else { return nil }
            self.init(fullName: fullName, isPrivate: object["private"] as? Bool == true, at: at)
        }
    }

    public init(global: Pick? = nil, folders: [FolderPick] = [], cloud: Pick? = nil, harnesses: [Pick] = [],
                newChatModes: [String: [String: String]]? = nil, addedRepos: [AddedRepo]? = nil) {
        self.global = global
        self.folders = folders
        self.cloud = cloud
        self.harnesses = harnesses
        self.newChatModes = newChatModes
        self.addedRepos = addedRepos
    }

    private enum CodingKeys: String, CodingKey { case global, folders, cloud, harnesses, newChatModes, addedRepos }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        global = try container.decodeIfPresent(Pick.self, forKey: .global)
        folders = try container.decodeIfPresent([FolderPick].self, forKey: .folders) ?? []
        cloud = try container.decodeIfPresent(Pick.self, forKey: .cloud)
        harnesses = try container.decodeIfPresent([Pick].self, forKey: .harnesses) ?? []
        newChatModes = try container.decodeIfPresent([String: [String: String]].self, forKey: .newChatModes)
        addedRepos = try? container.decodeIfPresent([AddedRepo].self, forKey: .addedRepos)
    }

    /// The added repositories kept (the page keeps as many); the least recently used goes first.
    public static let maxAddedRepos = 50

    /// Records `repo` as the newest added repository (one per name, any case). False when nothing changed.
    public mutating func record(_ repo: AddedRepo) -> Bool {
        let key = repo.fullName.lowercased()
        var repos = addedRepos ?? []
        if let existing = repos.first(where: { $0.fullName.lowercased() == key }) {
            // An older add arriving late (another page's) never moves a newer one back.
            guard existing.at < repo.at else { return false }
            repos.removeAll { $0.fullName.lowercased() == key }
        }
        repos.append(repo)
        repos.sort { $0.at > $1.at }
        addedRepos = Array(repos.prefix(Self.maxAddedRepos))
        return true
    }

    /// The agents kept per mode bucket (the page keeps as many).
    public static let maxModeAgents = 32

    /// Records (or, for a forget, drops) `pick`'s mode in its bucket. False when nothing changed.
    public mutating func record(_ pick: AgentPaneRememberedPick.NewChatMode) -> Bool {
        var bucketModes: [String: String] = newChatModes?[pick.bucket] ?? [:]
        if pick.forget {
            guard bucketModes[pick.harness] == pick.mode else { return false }
            bucketModes[pick.harness] = nil
        } else {
            guard bucketModes[pick.harness] != pick.mode else { return false }
            // A new agent past the cap is not kept; the ones already kept stay.
            guard bucketModes[pick.harness] != nil || bucketModes.count < Self.maxModeAgents else { return false }
            bucketModes[pick.harness] = pick.mode
        }
        var modes: [String: [String: String]] = newChatModes ?? [:]
        modes[pick.bucket] = bucketModes.isEmpty ? nil : bucketModes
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
    /// Post-onboarding one-time inline agent setup was shown or dismissed (`postOnboardingAgents: "dismissed"`).
    public var dismissesPostOnboardingAgents = false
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
    /// A GitHub repository added as a project or picked again in the folder menu (`addedRepo`): kept for the
    /// menu's recent list past the launch (``AgentPaneLastPicks/addedRepos``).
    public var addedRepo: AgentPaneLastPicks.AddedRepo?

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
            guard let object: [String: Any] = value as? [String: Any],
                  let bucketName = object["bucket"] as? String, Self.buckets.contains(bucketName),
                  let harness = object["harness"] as? String, !harness.isEmpty, harness.count <= 128,
                  let mode = object["mode"] as? String, !mode.isEmpty, mode.count <= 128 else { return nil }
            self.init(bucket: bucketName, harness: harness, mode: mode, forget: object["forget"] as? Bool == true)
        }
    }

    private static let cloudRepoRegex = try? NSRegularExpression(pattern: #"^github:[^/\s]+/[^/\s]+$"#)

    /// A folder (absolute) or a GitHub repository (`github:owner/name`), at most 4096 characters.
    public static func isCloudPick(_ value: String) -> Bool {
        guard value.count <= 4096 else { return false }
        if value.hasPrefix("/") { return true }
        guard value.hasPrefix("github:") else { return false }
        return AgentPaneLastPicks.isValidRepoFullName(value, startOffset: 7)
    }

    public init(agent: String, model: String? = nil, folder: String? = nil) {
        self.agent = agent
        self.model = model
        self.folder = folder
    }
}
