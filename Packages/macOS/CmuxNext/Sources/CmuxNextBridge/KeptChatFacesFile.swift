import CmuxNextCompat
public import CmuxNextDaemon
public import CmuxNextWakeups
public import Foundation
import os

/// Where the chat tabs' kept faces (``KeptChatFaces``) live: beside the sidebar snapshot, in the build's own
/// folder. Read once per launch before the first window (small and capped, like the sidebar snapshot), written
/// at quit.
public nonisolated struct KeptChatFacesFile: Sendable {
    public static let fileName = "kept-chat-faces-v1.json"
    /// A larger file is refused: the writer caps faces and icon bytes far under it.
    static let maximumBytes = 4 * 1024 * 1024

    public let url: URL

    public init(url: URL) { self.url = url }

    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "kept-chat-faces")

    /// The file in `folder` (the sidebar snapshot's); nil without one (tests, showcase).
    public static func beside(folder: URL?) -> KeptChatFacesFile? {
        folder.map { KeptChatFacesFile(url: $0.appending(path: fileName)) }
    }

    /// The kept faces; nil when there is no file (a first launch) or it cannot be read.
    public func read() -> KeptChatFaces? {
        guard let size = (try? url.blockingResourceValues(forKeys: [.fileSizeKey]))?.fileSize else { return nil }
        guard size <= Self.maximumBytes else {
            Self.logger.error("kept chat faces not read: \(size, privacy: .public) bytes is over \(Self.maximumBytes, privacy: .public)")
            return nil
        }
        // One capped read of a small local file before the first window, as the sidebar snapshot's (SidebarSnapshotFile.read).
        guard let data = try? Data(blockingContentsOf: url), let kept = KeptChatFaces(data: data) else {
            Self.logger.error("kept chat faces not read: unreadable or another schema")
            return nil
        }
        return kept
    }

    /// Writes `kept` atomically on `work`'s file lane, owner-only; an empty one removes the file, so a later launch
    /// draws nothing stale. The quit waits for it (``ShutdownBehavior/blockShutdown``).
    public func write(_ kept: KeptChatFaces, on work: BackgroundWork) async throws {
        let url = url, data = kept.isEmpty ? nil : try kept.encoded()
        try await work.run(.userVisible, mayBlock: .files, shutdown: .blockShutdown) {
            let files = FileManager.checked
            guard let data else { try? files.removeItem(at: url); return }
            try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try data.blockingWrite(to: url, options: [.atomic])
            try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }
}

extension KeptChatFacesFile {
    /// What a launch read: the file (nil without a sidebar snapshot) and the harness icons it kept.
    public struct Launch: Sendable {
        public let file: KeptChatFacesFile?
        public let icons: HarnessIcons
    }

    /// Reads and decodes the kept chat faces file off the main actor on `work`'s file lane while AppKit starts.
    public static func startLaunchRead(beside sidebar: URL?, on work: BackgroundWork) -> Task<KeptChatFaces?, Never> {
        let file = beside(folder: sidebar?.deletingLastPathComponent())
        return Task {
            guard let file else { return nil }
            return try? await work.run(.userBlocking, mayBlock: .files) { file.read() }
        }
    }

    /// The file beside the sidebar snapshot at `sidebar`, its faces laid into `turns` before the first window.
    /// Pass `preloaded` (from ``startLaunchRead(beside:on:)``) to skip synchronous disk I/O and decoding on `@MainActor`.
    @MainActor public static func launch(beside sidebar: URL?, preloaded: KeptChatFaces?? = nil, turns: AgentTurnStateStore = .shared) -> Launch {
        let file = beside(folder: sidebar?.deletingLastPathComponent())
        return Launch(file: file, icons: file?.seed(turns, preloaded: preloaded) ?? .none)
    }

    /// Lays the file's faces into `turns` before the first window and answers the kept harness icons
    /// (``HarnessIconBook``'s `kept`): one call at launch.
    @MainActor public func seed(_ turns: AgentTurnStateStore = .shared, preloaded: KeptChatFaces?? = nil) -> HarnessIcons {
        guard let kept = preloaded ?? read() else { return .none }
        turns.seed(kept)
        return HarnessIcons(specs: kept.harnessIcons, newChatTrio: kept.newChatTrio)
    }

    /// Keeps what `store`'s chat tabs read as (their chats, `icons` of their harnesses) for the next launch.
    @MainActor public func save(store: DaemonStore, icons: HarnessIcons, on work: BackgroundWork, turns: AgentTurnStateStore = .shared) async {
        let tabs = store.workspaces.flatMap(\.allTabs).compactMap(\.agentSession)
        let kept = turns.keptFaces(sessions: tabs.compactMap(\.session), harnesses: Set(tabs.compactMap(\.harness)), icons: icons)
        try? await write(kept, on: work) // a failed write leaves the last quit's faces: the live watch corrects them
    }
}
