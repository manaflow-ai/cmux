public import Foundation

/// What the confirmation shows before a classic import run writes anything.
public nonisolated struct ClassicImportReplyPreview: Decodable, Sendable, Equatable {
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

/// The consent prompt has no counts. Detailed previews describe a decoded save.
public nonisolated struct ClassicImportPreview: Equatable, Sendable {
    public var counts: ClassicImportReplyPreview?
    /// The classic bundle id whose save this imports.
    public var bundleID: String
    /// When classic saved it (seconds since 1970).
    public var savedAt: Double
    /// Whether that classic app is open now: this is its last autosave, not its quit save.
    public var classicRunning: Bool

    public init(counts: ClassicImportReplyPreview?, bundleID: String, savedAt: Double, classicRunning: Bool) {
        self.counts = counts
        self.bundleID = bundleID
        self.savedAt = savedAt
        self.classicRunning = classicRunning
    }
}
