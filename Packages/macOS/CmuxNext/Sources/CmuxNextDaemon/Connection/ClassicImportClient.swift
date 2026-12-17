public import Foundation

/// The one-time move from classic cmux on the daemon (`classic_import.*`, the
/// `cmux-classic-import` crate, plans/cmux-next/classic-migration-DESIGN.md).
/// The daemon finds and reads classic's saved session, keeps the migration
/// ledger and backups, decides whether a launch runs and plans what a run
/// makes; the app asks the person and makes the workspaces. Both operations
/// are the verified app's only (user or app origin).
public struct ClassicImportClient: Sendable {
    /// Advertised by daemons that support metadata-only probes before consent.
    public static let capability = DaemonCapability.classicImportProbe.rawValue

    public let connection: DaemonConnection
    /// This app's bundle id: the daemon keeps the ledger under it and prefers its classic channel.
    public let bundleID: String

    public init(connection: DaemonConnection, bundleID: String) {
        self.connection = connection
        self.bundleID = bundleID
    }

    /// The daemon checks known paths and NEXT's ledger without opening Classic's files.
    public func probe(_ mode: ClassicImportMode) async throws -> ClassicImportReply {
        try await requestPlan(mode, consented: false)
    }

    /// Read the saved session and lifecycle state once the person accepts the import.
    public func planAfterConsent(_ mode: ClassicImportMode) async throws -> ClassicImportReply {
        try await requestPlan(mode, consented: true)
    }

    private func requestPlan(_ mode: ClassicImportMode, consented: Bool) async throws -> ClassicImportReply {
        let params: [String: JSONValue] = ["bundle_id": .string(bundleID), "mode": .string(mode.rawValue), "consented": .bool(consented)]
        return try await connection.resourceRequest({ id in
            ResourceRequestEnvelope(id: id, operation: "classic_import.plan", params: params, idempotencyKey: nil)
        }, as: ClassicImportReply.self, requiring: Self.capability)
    }

    /// `classic_import.record`: one ledger step, replayed by its idempotency key.
    @discardableResult
    public func record(_ event: ClassicImportEvent, observed: String? = nil) async throws -> ClassicImportRecordResult {
        var fields: [String: JSONValue] = ["bundle_id": .string(bundleID)]
        if let observed { fields["observed"] = .string(observed) }
        fields.merge(event.fields) { _, new in new }
        let params = fields
        return try await connection.resourceRequest({ id in
            ResourceRequestEnvelope(id: id, operation: "classic_import.record", params: params,
                                    idempotencyKey: UUID().uuidString.lowercased())
        }, as: ResourceMutationResult<ClassicImportRecordResult>.self, requiring: Self.capability).value
    }
}

/// Who started a run.
public enum ClassicImportMode: String, Sendable {
    /// At launch, by itself.
    case automatic
    /// Import Workspaces from Classic cmux.
    case manual
}

/// One `classic_import.record` step.
public enum ClassicImportEvent: Sendable {
    /// A launch's first contact with nothing to record.
    case seen
    /// First contact while NEXT was already in use. Record only the file metadata stamp.
    case baseline
    /// The person accepted. Snapshot terminal settings and agent harnesses into NEXT.
    case settings
    /// The launch's preview was cancelled: later launches stop asking.
    case decline(source: JSONValue?)
    /// A confirmed run starts: the daemon backs up `backups` (classic's files read).
    case begin(source: JSONValue, backups: [String], cloudVMKeys: [String], appVersion: String?)
    case workspace(key: String, stage: Stage, nextWorkspace: String? = nil, resumes: [SurfaceID: ClassicSessionAgent] = [:])
    case group(classic: String, next: String)
    case finish(source: JSONValue?, cloudVMKeys: [String], appVersion: String?)

    public enum Stage: String, Sendable { case pending, created, done, skipped }

    var fields: [String: JSONValue] {
        func texts(_ values: [String]) -> JSONValue { .array(values.map(JSONValue.string)) }
        var fields: [String: JSONValue]
        switch self {
        case .seen: fields = ["event": .string("seen")]
        case .baseline: fields = ["event": .string("baseline")]
        case .settings: fields = ["event": .string("settings")]
        case .decline(let source): fields = ["event": .string("decline"), "source": source ?? .null]
        case .begin(let source, let backups, let keys, let version):
            fields = ["event": .string("begin"), "source": source, "backups": texts(backups), "cloud_vm_keys": texts(keys)]
            if let version { fields["app_version"] = .string(version) }
        case .workspace(let key, let stage, let next, let resumes):
            fields = ["event": .string("workspace"), "key": .string(key), "stage": .string(stage.rawValue)]
            if let next { fields["next_workspace"] = .string(next) }
            if !resumes.isEmpty {
                fields["terminal_resumes"] = .array(resumes.sorted { $0.key < $1.key }.map { surface, agent in
                    .object(["surface": .number(Double(surface.rawValue)), "agent": agent.resumeFields])
                })
            }
        case .group(let classic, let next):
            fields = ["event": .string("group"), "classic_group": .string(classic), "next_group": .string(next)]
        case .finish(let source, let keys, let version):
            fields = ["event": .string("finish"), "source": source ?? .null, "cloud_vm_keys": texts(keys)]
            if let version { fields["app_version"] = .string(version) }
        }
        return fields
    }
}

/// What `classic_import.record` left in the ledger.
public struct ClassicImportRecordResult: Decodable, Sendable {
    /// `inProgress` or `completed`; nil when there is no ledger.
    public var state: String?
    public var runs: Int
    /// Ledger entries (workspaces recorded).
    public var workspaces: Int
}

/// `classic_import.plan`'s reply.
public struct ClassicImportReply: Decodable, Sendable {
    /// What the ledger file held: `none` (first contact), `ledger`, `newer`, `unreadable` or `failed`.
    public var ledger: String
    /// A known Classic input exists. Probing never opens it.
    public var available: Bool
    /// The last accepted import finished and its restored workspaces are still here.
    public var alreadyImported: Bool
    public var observed: String?
    /// The accepted plan found settings and no saved workspaces.
    public var settingsOnly: Bool
    /// Whether an automatic run starts; nil for a manual run.
    public var decision: Decision?
    /// The classic save read, echoed back by `begin` and `finish`; `bundleID` and `modifiedAt` name it.
    public var source: JSONValue?
    /// Classic's files the run read, for `begin` to back up.
    public var backups: [String]
    /// Why there is no plan (an unreadable save, a newer or unreadable ledger).
    public var error: String?
    public var plan: ClassicMigrationPlan?
    public var preview: Preview?
    /// Whether the classic app that saved `source` is open now and may still save.
    public var classicRunning: Bool
    /// This app is the classic app whose save is read, updated in place (cmux 2.0 under `com.cmuxterm.app` after
    /// Sparkle replaced classic stable): the save is the person's own data from before the update, so the launch's
    /// run migrates it, settings included, without asking (`Finder::in_place`, `plan::decision_for`).
    public var inPlace: Bool

    enum CodingKeys: String, CodingKey {
        case ledger, available, alreadyImported = "already_imported", observed, settingsOnly = "settings_only", decision, source, backups, error, plan, preview, classicRunning = "classic_running", inPlace = "in_place"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        ledger = try container.decode(String.self, forKey: .ledger)
        available = try container.decodeIfPresent(Bool.self, forKey: .available) ?? false
        alreadyImported = try container.decodeIfPresent(Bool.self, forKey: .alreadyImported) ?? false
        observed = try container.decodeIfPresent(String.self, forKey: .observed)
        settingsOnly = try container.decodeIfPresent(Bool.self, forKey: .settingsOnly) ?? false
        decision = try container.decodeIfPresent(Decision.self, forKey: .decision)
        source = try container.decodeIfPresent(JSONValue.self, forKey: .source).flatMap { $0 == .null ? nil : $0 }
        backups = try container.decodeIfPresent([String].self, forKey: .backups) ?? []
        error = try container.decodeIfPresent(String.self, forKey: .error)
        plan = try container.decodeIfPresent(ClassicMigrationPlan.self, forKey: .plan)
        preview = try container.decodeIfPresent(Preview.self, forKey: .preview)
        classicRunning = try container.decodeIfPresent(Bool.self, forKey: .classicRunning) ?? false
        inPlace = try container.decodeIfPresent(Bool.self, forKey: .inPlace) ?? false
    }

    /// The classic bundle id that saved `source`.
    public var sourceBundleID: String? { source?["bundleID"]?.stringValue }
    /// When classic saved `source` (seconds since 1970).
    public var savedAt: Double { source?["modifiedAt"]?.doubleValue ?? 0 }

    /// `{"decision": "first_run" | "resume" | "merge" | "skip", "reason": ...}`.
    public struct Decision: Decodable, Sendable, Equatable {
        public var decision: String
        /// Why it skips: `no_classic_session`, `unchanged`, `classic_running`, `ledger_not_usable`, `in_use_before`, `declined`.
        public var reason: String?

        public var skips: Bool { decision == "skip" }

        public init(decision: String, reason: String? = nil) {
            self.decision = decision
            self.reason = reason
        }
    }

    /// What the confirmation shows before a run writes anything.
    public struct Preview: Decodable, Sendable, Equatable {
        /// `stable`, `nightly`, `release_candidate`, `staging` or `debug`.
        public var channel: String
        public var workspaces: Int
        public var skippedCloudVMs: Int
        public var cleanupWorkspaces: Int
        public var browserTabs: Int
        public var localFilePages: Int
        public var sshWorkspaces: Int
        public var agentChats: Int

        public init(channel: String = "stable", workspaces: Int, skippedCloudVMs: Int = 0, cleanupWorkspaces: Int = 0, browserTabs: Int = 0,
                    localFilePages: Int = 0, sshWorkspaces: Int = 0, agentChats: Int = 0) {
            self.channel = channel
            self.workspaces = workspaces
            self.skippedCloudVMs = skippedCloudVMs
            self.cleanupWorkspaces = cleanupWorkspaces
            self.browserTabs = browserTabs
            self.localFilePages = localFilePages
            self.sshWorkspaces = sshWorkspaces
            self.agentChats = agentChats
        }

        enum CodingKeys: String, CodingKey {
            case channel, workspaces, skippedCloudVMs = "skipped_cloud_vms", cleanupWorkspaces = "cleanup_workspaces",
                 browserTabs = "browser_tabs", localFilePages = "local_file_pages", sshWorkspaces = "ssh_workspaces",
                 agentChats = "agent_chats"
        }
    }
}

/// The consent prompt has no counts. Detailed previews describe a decoded save.
public struct ClassicImportPreview: Equatable, Sendable {
    public var counts: ClassicImportReply.Preview?
    /// The classic bundle id whose save this imports.
    public var bundleID: String
    /// When classic saved it (seconds since 1970).
    public var savedAt: Double
    /// Whether that classic app is open now: this is its last autosave, not its quit save.
    public var classicRunning: Bool

    public init(counts: ClassicImportReply.Preview?, bundleID: String, savedAt: Double, classicRunning: Bool) {
        self.counts = counts
        self.bundleID = bundleID
        self.savedAt = savedAt
        self.classicRunning = classicRunning
    }

    public init(reply: ClassicImportReply) {
        self.init(counts: reply.preview,
                  bundleID: reply.sourceBundleID ?? "com.cmuxterm.app", savedAt: reply.savedAt, classicRunning: reply.classicRunning)
    }
}

/// What one run makes, as the daemon planned it.
public struct ClassicMigrationPlan: Decodable, Sendable, Equatable {
    public var windows: [Window]
    public var groups: [Group]
    /// Workspaces a cut-off run left half made: closed before they are made again.
    public var cleanup: [String]
    /// Why each classic workspace left out stays: `already_migrated`, `duplicate` or `cloud_vm`.
    public var skipped: [String: String]

    /// One classic window's workspaces that come over, plus its per-window Dock (cmux#74660).
    public struct Window: Decodable, Sendable, Equatable {
        public var frame: CGRect?
        public var selectedKey: String?
        public var workspaces: [ClassicSessionWorkspace]
        public var dock: ClassicSessionWorkspace?
        enum CodingKeys: String, CodingKey { case frame, selectedKey = "selected_key", workspaces, dock }
        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            frame = try container.decodeIfPresent(Rect.self, forKey: .frame).map { CGRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height) }
            selectedKey = try container.decodeIfPresent(String.self, forKey: .selectedKey)
            workspaces = try container.decode([ClassicSessionWorkspace].self, forKey: .workspaces)
            dock = try container.decodeIfPresent(ClassicSessionWorkspace.self, forKey: .dock)
        }
        private struct Rect: Decodable { var x, y, width, height: Double }
    }

    /// A classic group the run needs; `existing` is the group an earlier run made, nil makes one.
    public struct Group: Decodable, Sendable, Equatable {
        public var classic: ClassicSessionGroup
        public var existing: String?
    }

    /// Every workspace that comes over, window after window.
    public var workspaces: [ClassicSessionWorkspace] { windows.flatMap(\.workspaces) }
    /// Whether the run has nothing to make.
    public var isEmpty: Bool { windows.isEmpty && groups.allSatisfy { $0.existing != nil } && cleanup.isEmpty }
    /// The Cloud VM workspaces it leaves, recorded as skipped.
    public var cloudVMKeys: [String] { skipped.filter { $0.value == "cloud_vm" }.map(\.key).sorted() }
    public var alreadyMigrated: Int { skipped.values.count { $0 == "already_migrated" } }
}

/// A sidebar group of a classic window.
public struct ClassicSessionGroup: Decodable, Sendable, Equatable {
    public var id: String
    public var name: String
    public var collapsed: Bool
    public var pinned: Bool
    public var color: String?
    public var icon: String?
}

/// One classic workspace.
public struct ClassicSessionWorkspace: Decodable, Sendable, Equatable {
    public var name: String
    public var workingDirectory: String
    public var layout: ClassicSessionLayout
    /// The SSH host its terminals ran on; nil for a local workspace.
    public var remote: ClassicSessionRemote?
    public var cloudVM: String?
    /// Whether it had panels that do not come over (markdown, file preview).
    public var leftOutPanels: Bool
    /// Classic's identity across saves; the ledger keys on it.
    public var key: String
    public var color: String?
    public var pinned: Bool
    public var groupID: String?

    enum CodingKeys: String, CodingKey {
        case name, workingDirectory = "working_directory", layout, remote, cloudVM = "cloud_vm",
             leftOutPanels = "left_out_panels", key, color, pinned, groupID = "group_id"
    }
}

/// Where a classic SSH workspace ran.
public struct ClassicSessionRemote: Decodable, Sendable, Equatable {
    public var destination: String
    public var port: Int?

    /// `[user@]host[:port]`, an IPv6 host in brackets, port 22 left out (`Remote::ssh_destination`).
    public var sshDestination: String {
        let parts = destination.split(separator: "@", omittingEmptySubsequences: false)
        let user = parts.count > 1 ? parts.dropLast().joined(separator: "@") + "@" : ""
        var host = parts.last.map(String.init) ?? destination
        if host.contains(":"), !host.hasPrefix("[") { host = "[\(host)]" }
        guard let port, port != 22 else { return user + host }
        return "\(user)\(host):\(port)"
    }
}

/// A Claude Code or Codex session classic recorded on a terminal.
public struct ClassicSessionAgent: Decodable, Sendable, Equatable {
    public var harness: String
    public var sessionID: String
    public var workingDirectory: String?

    /// Nil from a daemon that predates terminal resume. Never submit new fields to it.
    public var autoResume: Bool?
    public var accountDirectory: String?

    enum CodingKeys: String, CodingKey {
        case harness, sessionID = "session_id", workingDirectory = "working_directory"
        case autoResume = "auto_resume", accountDirectory = "account_directory"
    }

    fileprivate var resumeFields: JSONValue {
        var fields: [String: JSONValue] = ["harness": .string(harness), "session_id": .string(sessionID),
                                          "auto_resume": .bool(autoResume == true)]
        if let accountDirectory { fields["account_directory"] = .string(accountDirectory) }
        return .object(fields)
    }
}

/// A terminal or browser tab.
public struct ClassicSessionTab: Decodable, Sendable, Equatable {
    public var workingDirectory: String?
    public var title: String?
    /// A browser tab's page; nil for a terminal.
    public var url: String?
    public var agent: ClassicSessionAgent?
    /// What the terminal prints once above its first prompt: classic's scrollback, already
    /// cut to classic's limits and stripped to text and color by the daemon.
    public var scrollback: String?

    enum CodingKeys: String, CodingKey { case workingDirectory = "working_directory", title, url, agent, scrollback }
}

/// A pane and its tabs.
public struct ClassicSessionPane: Decodable, Sendable, Equatable {
    public var tabs: [ClassicSessionTab]
    public var selectedTab: Int

    enum CodingKeys: String, CodingKey { case tabs, selectedTab = "selected_tab" }
}

/// The classic split tree: `{"pane": {...}}` or `{"split": {orientation, ratio, first, second}}`.
public indirect enum ClassicSessionLayout: Decodable, Sendable, Equatable {
    case pane(ClassicSessionPane)
    case split(orientation: Orientation, ratio: Double, first: ClassicSessionLayout, second: ClassicSessionLayout)

    public enum Orientation: String, Decodable, Sendable { case horizontal, vertical }

    enum CodingKeys: String, CodingKey { case pane, split }
    private struct Split: Decodable {
        var orientation: Orientation
        var ratio: Double
        var first: ClassicSessionLayout
        var second: ClassicSessionLayout
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let pane = try container.decodeIfPresent(ClassicSessionPane.self, forKey: .pane) {
            self = .pane(pane)
        } else {
            let split = try container.decode(Split.self, forKey: .split)
            self = .split(orientation: split.orientation, ratio: split.ratio, first: split.first, second: split.second)
        }
    }

    /// The tree with only the tabs `keep` accepts; a side left with none closes up. Nil when none is kept.
    public func keeping(_ keep: (ClassicSessionTab) -> Bool) -> ClassicSessionLayout? {
        switch self {
        case .pane(let pane):
            let kept = pane.tabs.enumerated().filter { keep($0.element) }
            let tabs = kept.map(\.element)
            guard !tabs.isEmpty else { return nil }
            let selectedTab = kept.firstIndex { $0.offset == pane.selectedTab } ?? 0
            return .pane(ClassicSessionPane(tabs: tabs, selectedTab: selectedTab))
        case .split(let orientation, let ratio, let first, let second):
            switch (first.keeping(keep), second.keeping(keep)) {
            case (let a?, let b?): return .split(orientation: orientation, ratio: ratio, first: a, second: b)
            case (let a, let b): return a ?? b
            }
        }
    }

    /// Leaves in the same order as the built split tree's pane IDs.
    public var panes: [ClassicSessionPane] {
        switch self {
        case .pane(let pane): [pane]
        case .split(_, _, let first, let second): first.panes + second.panes
        }
    }

    /// Tabs in pane order, first side first.
    public var tabs: [ClassicSessionTab] {
        switch self {
        case .pane(let pane): pane.tabs
        case .split(_, _, let first, let second): first.tabs + second.tabs
        }
    }
}
