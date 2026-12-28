import Foundation

/// What an agent tab no one has sent a message in yet starts with, and what its composer may pick
/// before that first message, as the tab's Mac reports them: acpmux's `_acpmux/harnesses` (the
/// start model and effort, the modes its chats report) and `_acpmux/models` (the models, each with
/// its effort levels), read into ``AgentCatalog``. Nothing here is a list of the phone's own: a
/// harness the Mac does not list gives no choices (Aziz, 2026-12-04: "make sure all the real
/// picker values are fetched from the Mac beforehand").
///
/// `picks` are the person's choices made before the first message. Every value in force is the
/// pick when there is one, else what the Mac picked last for a new chat (acpmux `lastPicks`), else
/// what the Mac says a new chat of the harness starts on.
public struct AgentNewChatChoices: Hashable, Sendable {
    /// The harness the tab's chat starts on: the tab's own, else the Mac's default (acpmux
    /// `defaultHarness`, which the daemon's start of a tab that names none runs).
    public var harness: AgentHarnessChoice
    /// Every agent the Mac lists, in its order (empty when built from one agent): the picker offers
    /// the others too, each with its own models, as the Mac's composer picker lists every harness
    /// (`ComposerPickers.tsx`), and a pick of another's model switches the chat's agent
    /// (``switched(to:)``). One the Mac can't run now shows with the Mac's reason.
    public var harnesses: [AgentHarnessChoice]
    /// What the Mac's New Tab picked last (acpmux `lastPicks`) and the chat's folder: a new chat shows,
    /// and starts on, the Mac's last model and mode for its agent until the person picks another, as
    /// the Mac's composer opens on them.
    public var lastPicks: AgentLastPicks?
    public var folder: String?
    /// The Mac's default needs a choice this phone cannot send. Start the agent shown instead.
    private var nameShownHarness = false

    public init(harness: AgentHarnessChoice, harnesses: [AgentHarnessChoice] = [], lastPicks: AgentLastPicks? = nil,
                folder: String? = nil) {
        self.harness = harness
        self.harnesses = harnesses
        self.lastPicks = lastPicks
        self.folder = folder
    }

    /// The choices for a tab whose record names `harness` (nil or empty: the agent the Mac picked
    /// last in `folder`, as its New Agent Chat starts, ``AgentCatalog/resolve(_:folder:)``), or nil
    /// when the Mac does not list that harness.
    public init?(catalog: AgentCatalog, harness id: String?, folder: String? = nil) {
        harnesses = catalog.harnesses
        lastPicks = catalog.lastPicks
        self.folder = folder
        if let id, !id.isEmpty {
            guard let named = catalog.harness(id) else { return nil }
            self.harness = named
            return
        }
        guard let mac = catalog.resolve(.macDefault, folder: folder)?.harness
            ?? catalog.harnesses.first(where: \.isDefault) ?? catalog.defaultChoice else { return nil }
        self.harness = mac
        nameShownHarness = catalog.defaultRequiresInferenceMode
    }

    /// The choices with `id` as the chat's agent, over the same list: what the first message starts
    /// once the person picked another agent's model. nil when the Mac lists no such agent, or a
    /// phone can't start it (its row shows the Mac's reason and picks nothing).
    public func switched(to id: String) -> AgentNewChatChoices? {
        guard let next = harnesses.first(where: { $0.id == id }), next.canStart else { return nil }
        return AgentNewChatChoices(harness: next, harnesses: harnesses, lastPicks: lastPicks, folder: folder)
    }

    /// The model the Mac picked last on the chat's agent, when that agent still lists it.
    var lastModel: String? {
        lastPicks?.model(harness: harness.id, folder: folder)
            .flatMap { id in harness.models.isEmpty || harness.models.contains { $0.id == id || $0.aliases.contains(id) } ? id : nil }
    }

    /// The mode the Mac's next new chat on the chat's agent starts in, when the agent reports it.
    var lastMode: String? {
        lastPicks?.modes[harness.id].flatMap { id in modes.contains { $0.id == id } ? id : nil }
    }

    /// The agents other than the chat's, as the picker lists them below its own.
    public var otherHarnesses: [AgentHarnessChoice] { harnesses.filter { $0.id != harness.id } }

    /// The models the picker lists under another agent `other`: its current releases, as
    /// ``models(_:)`` lists the chat's own (what a chat of it would start on).
    public static func models(of other: AgentHarnessChoice) -> [AgentModelChoice] {
        AgentNewChatChoices(harness: other).models(AgentChatStart())
    }

    /// The Mac's older releases of another agent (``olderModels()``), for its Older Models submenu.
    public static func olderModels(of other: AgentHarnessChoice) -> [AgentModelChoice] {
        AgentNewChatChoices(harness: other).olderModels()
    }

    /// The harness's older releases the Mac lists (acpmux leaves them out of `topModels`) that the
    /// Mac's account can run, without the "Default" stand-in or a row that is another's alias.
    /// Aziz, 2026-12-19: "is it possible to also show older models".
    public func olderModels() -> [AgentModelChoice] {
        harness.models.filter { model in
            model.id != "default" && !model.isCurrent && model.unavailableReason == nil
                && !harness.models.contains { $0.id != model.id && $0.aliases.contains(model.id) }
        }
    }

    /// The models the picker lists: the harness's current releases (acpmux `topModels`) that the
    /// Mac's account can run, without the "Default" stand-in or a row that is another's alias, as
    /// the phone's New Task lists them; the model in force joins them when it is an older release.
    /// A harness whose only model is its stand-in lists that.
    public func models(_ picks: AgentChatStart) -> [AgentModelChoice] {
        let releases = harness.models.filter { model in
            model.id != "default" && !harness.models.contains { $0.id != model.id && $0.aliases.contains(model.id) }
        }
        guard !releases.isEmpty else { return harness.models }
        let current = model(picks)
        return releases.filter { ($0.isCurrent && $0.unavailableReason == nil) || $0.id == current }
    }

    /// The model in force: the person's pick, else the one a new chat starts on (acpmux
    /// `start.model`, by its release id when it names an alias); nil when the Mac named none.
    public func model(_ picks: AgentChatStart) -> String? {
        picks.model ?? lastModel ?? harness.offeredDefaultModel
    }

    /// The effort levels the model in force takes, named as the harness's chats name them.
    public func efforts(_ picks: AgentChatStart) -> [AgentSettingChoice] {
        harness.efforts(model: model(picks))
    }

    /// The effort in force: the person's pick when the model takes it, else the Mac's start effort
    /// (acpmux `start.effort`) when the model takes it, else the model's own default level.
    public func effort(_ picks: AgentChatStart) -> String? {
        let offered = Set(efforts(picks).map(\.id))
        let candidates = [picks.effort, harness.startEffort, harness.model(model(picks))?.defaultEffort]
        return candidates.lazy.compactMap { $0 }.first { offered.contains($0) }
    }

    /// The effort option's id on this harness (`effort`, Codex's `reasoning_effort`).
    public var effortOptionID: String { harness.effortOption?.id ?? "effort" }

    /// The modes the Mac reports for the harness's chats (acpmux `reported.modes`), in its order.
    public var modes: [AgentSettingChoice] { harness.reportedModes }

    /// The mode in force: the person's pick, else the mode the Mac's next new chat on this agent starts
    /// in (``lastMode``); nil when neither, as the Mac decides it when the chat starts (its start
    /// level, the person's default permission mode).
    public func mode(_ picks: AgentChatStart) -> String? {
        picks.mode ?? lastMode
    }

    /// What the first message starts the chat with: nothing of the phone's when nothing was picked
    /// (the Mac's own start). Otherwise the harness shown and every pick, with the effort in force
    /// whenever the model or the effort was picked, so the chat runs the effort the picker showed,
    /// not one the Mac would pair with another model.
    public func start(_ picks: AgentChatStart) -> AgentChatStart {
        let picked = picks.model != nil || picks.effort != nil || picks.mode != nil || !picks.options.isEmpty
        // Nothing picked here: no picks of the phone's, so a New Tab's own picks stand; the start fills
        // what nobody picked from the Mac's last picks, as shown here (``AgentChatStart/fillingMacsLastPicks``).
        guard picked || nameShownHarness else { return picks }
        var start = picks
        start.harness = picks.harness ?? harness.id
        // What the picker shows for what was not picked: an effort picked alone runs on the model shown.
        // The mode shown but not picked stays unpicked: the start fills it from the Mac's last picks and
        // sets it quietly (``AgentChatStart/fillingMacsLastPicks``), where a picked mode the Mac refuses
        // (Full access off) is reported on the chat.
        start.model = picks.model ?? lastModel
        if picks.model != nil || picks.effort != nil { start.effort = effort(picks) }
        return start
    }
}

/// The last agent catalog each Mac reported (``AgentCatalog``: harness ids and names, models,
/// effort levels, modes), kept per account and Mac in memory and on disk, so a new agent tab shows
/// the Mac's choices at once while the Mac is asked again in the background. Only what the
/// catalog holds is kept: never a harness's command line, env or folders.
@MainActor
public final class AgentCatalogCache {
    public struct Entry: Codable, Hashable, Sendable {
        public var catalog: AgentCatalog
        public var savedAt: Date

        public init(catalog: AgentCatalog, savedAt: Date) {
            self.catalog = catalog
            self.savedAt = savedAt
        }
    }

    private var memory: [String: Entry] = [:]
    /// Keys read from disk already (found or not): a miss is not read again.
    private var looked: Set<String> = []
    private let directory: URL?

    /// `directory` nil keeps entries in memory only (tests, previews).
    public init(directory: URL?) {
        self.directory = directory
    }

    /// The cache in the app's Caches folder.
    public static func inCaches(_ name: String = "agent-catalogs") -> AgentCatalogCache {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        return AgentCatalogCache(directory: caches?.appendingPathComponent(name, isDirectory: true))
    }

    /// The app's one cache (sign-out empties it).
    public static let standard = AgentCatalogCache.inCaches()

    /// The catalog `mac` reported last to `account`'s phone, or nil.
    public func entry(account: String, mac: String) -> Entry? {
        let key = Self.key(account: account, mac: mac)
        if let entry = memory[key] { return entry }
        guard looked.insert(key).inserted, let url = file(key),
              let data = try? Data(contentsOf: url),
              let entry = try? JSONDecoder().decode(Entry.self, from: data) else { return nil }
        memory[key] = entry
        return entry
    }

    /// Keeps `catalog` as `mac`'s latest; the disk copy is written off the main actor.
    public func save(_ catalog: AgentCatalog, account: String, mac: String, at date: Date = Date()) {
        let key = Self.key(account: account, mac: mac)
        let entry = Entry(catalog: catalog, savedAt: date)
        guard memory[key] != entry else { return }
        memory[key] = entry
        looked.insert(key)
        guard let directory, let url = file(key), let data = try? JSONEncoder().encode(entry) else { return }
        #if canImport(Darwin)
        let options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
        let options: Data.WritingOptions = [.atomic]
        #endif
        Task.detached(priority: .utility) {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? data.write(to: url, options: options)
        }
    }

    /// Sign-out: no account's catalogs stay.
    public func removeAll() {
        memory = [:]
        looked = []
        guard let directory else { return }
        try? FileManager.default.removeItem(at: directory)
    }

    /// The file name an account's catalog of a Mac is kept under.
    public static func key(account: String, mac: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let safe = { (part: String) in String(part.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }) }
        return "\(safe(account))--\(safe(mac))"
    }

    private func file(_ key: String) -> URL? {
        directory?.appendingPathComponent(key + ".json")
    }
}
