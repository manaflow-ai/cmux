public import CmuxNextBrowserCore
import CmuxNextCompat
public import Foundation
public import Observation

/// What Page Info shows for a site's Dark Page row.
public nonisolated enum DarkPageStatus: String, Equatable, Sendable {
    case on
    case own
    case off
}

/// Per-profile Dark Page choices and observed per-host statuses, shared by WebKit and Chromium
/// through ``BrowserSharedStores``. Persists one JSON file per profile under the build's state
/// root (`BuildStatePaths`); incognito profiles and in-memory stores keep choices in memory only.
@Observable
@MainActor
public final class DarkPagesStore {
    /// Bumped whenever choices, statuses, known sites, or agent tabs change so `PageInfoController`
    /// re-renders automatically through its `ObservationLoop`.
    public private(set) var revision = 0
    public private(set) var knownDarkSites = DarkPagesKnownSites()

    @ObservationIgnored private let directory: URL?
    @ObservationIgnored private let offTheRecord: OffTheRecordProfiles
    @ObservationIgnored private var choices: [BrowserProfileID: [String: DarkPageSiteChoice]] = [:]
    @ObservationIgnored private var statuses: [BrowserProfileID: [String: DarkPageStatus]] = [:]
    @ObservationIgnored private var loadedProfiles: Set<BrowserProfileID> = []
    @ObservationIgnored private var requestedProfiles: Set<BrowserProfileID> = []
    @ObservationIgnored private var editedBeforeLoad: [BrowserProfileID: Set<String>] = [:]
    @ObservationIgnored private var pendingLoads: [BrowserProfileID: Task<Void, Never>] = [:]
    @ObservationIgnored private var lastWrite: Task<Void, Never>?
    /// Tabs that currently have Dark Reader injected, so background tabs and bfcache restores
    /// always disable cleanly while untouched light tabs pay zero IPC cost.
    @ObservationIgnored private var darkenedTabs: Set<BrowserTabID> = []
    /// Tabs taken over by an agent (notified from `markAgentDriven()` / `markAgentReading()`).
    @ObservationIgnored private var agentTabs: Set<BrowserTabID> = []
    /// Host observers; one returning false is dropped.
    @ObservationIgnored private var observers: [UUID: (BrowserProfileID, String) -> Bool] = [:]
    /// Agent-tab observers; one returning false is dropped.
    @ObservationIgnored private var agentObservers: [UUID: (BrowserTabID) -> Bool] = [:]
    @ObservationIgnored private var knownSitesLoaded = false
    @ObservationIgnored private var knownSitesTask: Task<Void, Never>?

    public init(directory: URL?, offTheRecord: OffTheRecordProfiles, knownDarkSites: DarkPagesKnownSites? = nil) {
        self.directory = directory
        self.offTheRecord = offTheRecord
        if let knownDarkSites {
            self.knownDarkSites = knownDarkSites
            knownSitesLoaded = true
        }
        offTheRecord.observeEnd { [weak self] profile in
            self?.choices[profile] = nil
            self?.statuses[profile] = nil
            self?.loadedProfiles.remove(profile)
            self?.requestedProfiles.remove(profile)
            self?.editedBeforeLoad[profile] = nil
            self?.revision += 1
        }
    }

    /// The stored override for `host` in `profile`, or `nil` when unset.
    public func choice(host: String, profile: BrowserProfileID) -> DarkPageSiteChoice? {
        let key = DarkPagesKnownSites.normalize(host)
        guard !key.isEmpty else { return nil }
        return loaded(profile)[key]
    }

    /// Stores `choice` (`nil` clears the override) for `host` in `profile` and notifies followers.
    public func set(_ choice: DarkPageSiteChoice?, host: String, profile: BrowserProfileID) {
        let key = DarkPagesKnownSites.normalize(host)
        guard !key.isEmpty else { return }
        var table = loaded(profile)
        guard table[key] != choice else { return }
        table[key] = choice
        choices[profile] = table
        revision += 1
        if loadedProfiles.contains(profile) || file(for: profile) == nil {
            save(table, profile: profile)
        } else {
            // Defer disk write until load() merges existing hosts so we never overwrite disk data.
            editedBeforeLoad[profile, default: []].insert(key)
        }
        notify(profile, key)
    }

    /// Last reported runtime status (`on`, `own`, `off`) for `host` in `profile`.
    public func status(host: String, profile: BrowserProfileID) -> DarkPageStatus {
        let key = DarkPagesKnownSites.normalize(host)
        if let reported = statuses[profile]?[key] { return reported }
        if choice(host: key, profile: profile) == .on { return .on }
        if isKnownDarkSite(key) { return .own }
        return .off
    }

    /// Updates the runtime status reported by the page script for `host` in `profile`.
    public func recordStatus(_ status: DarkPageStatus, host: String, profile: BrowserProfileID) {
        let key = DarkPagesKnownSites.normalize(host)
        guard !key.isEmpty else { return }
        var table = statuses[profile] ?? [:]
        guard table[key] != status else { return }
        table[key] = status
        statuses[profile] = table
        revision += 1
    }

    /// Tracks whether `tabID` currently has Dark Reader active in its document.
    public func setTabDarkened(_ darkened: Bool, tabID: BrowserTabID) {
        if darkened { darkenedTabs.insert(tabID) } else { darkenedTabs.remove(tabID) }
    }

    public func isTabDarkened(_ tabID: BrowserTabID) -> Bool {
        darkenedTabs.contains(tabID)
    }

    /// Records that an agent took over `tabID` and notifies active followers to disable Dark Page.
    public func markAgentTab(_ tabID: BrowserTabID) {
        guard agentTabs.insert(tabID).inserted else { return }
        revision += 1
        for (token, observer) in agentObservers where !observer(tabID) { agentObservers[token] = nil }
    }

    public func isAgentTab(_ tabID: BrowserTabID) -> Bool {
        agentTabs.contains(tabID)
    }

    /// True when `host` is in Dark Reader's known-dark-sites list (triggers lazy load if needed).
    public func isKnownDarkSite(_ host: String) -> Bool {
        ensureKnownSitesLoaded()
        return knownDarkSites.contains(host)
    }

    /// Calls `change` whenever a host's choice changes, until it returns false.
    public func observe(_ change: @escaping (BrowserProfileID, String) -> Bool) {
        observers[UUID()] = change
    }

    /// Calls `change` whenever an agent takes over a tab, until it returns false.
    public func observeAgentTabs(_ change: @escaping (BrowserTabID) -> Bool) {
        agentObservers[UUID()] = change
    }

    /// Loads `profile`'s stored choices off the main actor. Edits made before load finishes win and
    /// are persisted together with the loaded hosts.
    public func load(_ profile: BrowserProfileID) async {
        ensureKnownSitesLoaded()
        if let task = ensureLoadStarted(profile) {
            await task.value
        }
    }

    /// Waits for Dark Reader's known-dark-sites resource to load off the main actor.
    public func loadKnownSites() async {
        ensureKnownSitesLoaded()
        await knownSitesTask?.value
    }

    /// Waits for pending loads and writes (tests, shutdown).
    public func flush() async {
        while !pendingLoads.isEmpty || lastWrite != nil {
            let loads = Array(pendingLoads.values)
            let write = lastWrite
            for task in loads { await task.value }
            if let write {
                await write.value
                if lastWrite == write { lastWrite = nil }
            }
        }
    }

    private func ensureLoadStarted(_ profile: BrowserProfileID) -> Task<Void, Never>? {
        if let existing = pendingLoads[profile] { return existing }
        guard !requestedProfiles.contains(profile) else { return nil }
        requestedProfiles.insert(profile)
        guard let file = file(for: profile) else {
            loadedProfiles.insert(profile)
            return nil
        }
        let task = Task { [weak self] in
            let stored = await DarkPagesFile.read(file)
            guard let self else { return }
            let pendingEdits = self.editedBeforeLoad.removeValue(forKey: profile) ?? []
            var merged = stored
            let inMemory = self.choices[profile] ?? [:]
            for key in pendingEdits {
                merged[key] = inMemory[key]
            }
            self.choices[profile] = merged
            self.loadedProfiles.insert(profile)
            self.pendingLoads[profile] = nil
            if !pendingEdits.isEmpty {
                self.save(merged, profile: profile)
            }
            if !stored.isEmpty {
                self.revision += 1
                for host in stored.keys { self.notify(profile, host) }
            }
        }
        pendingLoads[profile] = task
        return task
    }

    private func ensureKnownSitesLoaded() {
        guard !knownSitesLoaded, knownSitesTask == nil else { return }
        knownSitesTask = Task { [weak self] in
            let sites = await DarkPagesFile.readKnownSites()
            guard let self else { return }
            if !self.knownSitesLoaded {
                self.knownDarkSites = sites
                self.knownSitesLoaded = true
                self.revision += 1
            }
            self.knownSitesTask = nil
        }
    }

    private func loaded(_ profile: BrowserProfileID) -> [String: DarkPageSiteChoice] {
        _ = ensureLoadStarted(profile)
        return choices[profile] ?? [:]
    }

    private func notify(_ profile: BrowserProfileID, _ host: String) {
        for (token, observer) in observers where !observer(profile, host) { observers[token] = nil }
    }

    private func save(_ table: [String: DarkPageSiteChoice], profile: BrowserProfileID) {
        guard let file = file(for: profile) else { return }
        let previous = lastWrite
        lastWrite = Task {
            await previous?.value
            await DarkPagesFile.write(table, to: file)
        }
    }

    private func file(for profile: BrowserProfileID) -> URL? {
        guard let directory, !offTheRecord.isOffTheRecord(profile) else { return nil }
        return directory.appending(path: profile.rawValue.uuidString + ".json", directoryHint: .notDirectory)
    }

    nonisolated static func defaultDirectory(paths: BuildStatePaths = .current) -> URL {
        let base = paths.ownRoot
            ?? paths.applicationSupport.appending(path: paths.build.bundleID ?? "com.cmuxterm.app.next", directoryHint: .isDirectory)
        return base.appending(path: "DarkPages", directoryHint: .isDirectory)
    }
}

/// Off-main-actor file IO for per-profile Dark Page choices and bundled known dark sites.
private actor DarkPagesFile {
    static let shared = DarkPagesFile()

    static func read(_ file: URL) async -> [String: DarkPageSiteChoice] { await shared.read(file) }
    static func write(_ table: [String: DarkPageSiteChoice], to file: URL) async { await shared.write(table, to: file) }
    static func readKnownSites() async -> DarkPagesKnownSites { await shared.readKnownSites() }

    private func read(_ file: URL) -> [String: DarkPageSiteChoice] {
        guard let data = try? Data(blockingContentsOf: file) else { return [:] }
        return (try? JSONDecoder().decode([String: DarkPageSiteChoice].self, from: data)) ?? [:]
    }

    private func write(_ table: [String: DarkPageSiteChoice], to file: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(table) else { return }
        try? FileManager.checked.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.blockingWrite(to: file, options: .atomic)
    }

    private func readKnownSites() -> DarkPagesKnownSites {
        guard let url = Bundle.module.url(forResource: "BrowserDarkSites", withExtension: "txt"),
              let data = try? Data(blockingContentsOf: url),
              let text = String(data: data, encoding: .utf8) else {
            return DarkPagesKnownSites()
        }
        return DarkPagesKnownSites.parse(text)
    }
}
