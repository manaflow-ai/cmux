import CmuxNextAgentPane
import CmuxNextWakeups
import Foundation

/// Files a local chat gets pasted that have no path on this Mac (any file, Lawrence 2026-10-20), written
/// owner-only under `~/Library/Application Support/cmux-next/Chat Uploads/[sessions/<session>/]<random>/<index>/<name>`:
/// staged as the page streams them and renamed into place, never copied again through the acpmux
/// socket (``AgentPeerUploads`` is for a peer's chat only).
/// Older `sessions/<session>/...` folders, no longer written, go after ``maximumAge`` (``sweep(_:now:)``, at
/// launch). Only folders named as the app names them are deleted.
@MainActor
struct AgentChatUploads {
    struct Target { var session: String; var tab: String }
    /// How long an upload is kept: acpmux's `uploadsMaxAgeDays` default for its own (`config.rs`).
    nonisolated static let maximumAge: TimeInterval = 30 * 24 * 60 * 60
    /// The folder under ``root`` that holds a folder per chat (``ChatUploadFolders``).
    nonisolated static let sessions = ChatUploadFolders.sessions
    /// The folder every local chat upload goes under.
    nonisolated static var root: URL? { ChatUploadFolders.standard?.root }

    /// The upload for chat tab `tab`, nil unless its folder is on this Mac (`isLocal`).
    static func uploader(tab: String, services: AppServices) -> AgentPaneUploader? {
        guard services.agentTabs.gitLink?(tab)?.isLocal == true, let root else { return nil }
        return { files in
            let folder = root.appending(path: UUID().uuidString.lowercased(), directoryHint: .isDirectory)
            do {
                let paths = try await Task.detached { try write(files, in: folder) }.value
                let uploads = zip(files, paths).map { file, path -> [String: Any] in ["name": file.name, "path": path] }
                return AgentPaneReply.success(["uploads": uploads])
            } catch {
                return AgentPaneReply.failure(code: "upload_failed", message: AgentChatUploadStrings.failed)
            }
        }
    }

    static func stager(tab: String, services: AppServices) -> AgentPaneUploadStager? {
        guard services.agentTabs.gitLink?(tab)?.isLocal == true, let root else { return nil }
        let session = services.agentTabs.session(of: tab).flatMap { ChatUploadFolders.isSessionName($0) ? $0 : nil } ?? "new"
        // An upload stays in its own tab, by its store id (a new tab's provisional id is rekeyed). One begun with no session ("new")
        // goes on once the chat starts (the prompt was sent while it streamed, #28647); another new chat's page never feeds it.
        let mine = { (target: Target) in services.agentTabs.resolve(target.tab) == tab && (target.session == session || target.session == "new") }
        return stager(root: root, session: session, tab: tab, stages: services.cloud.localUploads, work: services.work, mine: mine)
    }

    /// Test and native callers with a local upload root: the same staging state machine, no AppServices tab resolver.
    static func stager(root: URL, session: String, work: BackgroundWork = BackgroundWork()) -> AgentPaneUploadStager {
        let stages = AgentPaneStagedUploads<Target>(owner: "AgentChatUploads.testStageExpiry")
        return stager(root: root, session: session, tab: "", stages: stages, work: work, mine: { $0.session == session || $0.session == "new" })
    }

    private static func stager(root: URL, session: String, tab: String, stages: AgentPaneStagedUploads<Target>,
                               work: BackgroundWork, mine: @escaping (Target) -> Bool) -> AgentPaneUploadStager {
        return { request, sessionID in
            let failed = AgentPaneReply.failure(code: "upload_failed", message: AgentChatUploadStrings.failed)
            guard sessionID == nil || sessionID == session else { return failed }
            await stages.purge(work: work)
            switch request {
            case .begin(let name, let size, let batchToken, let manifest):
                guard AgentPaneStagedUploads<Target>.acceptsBegin(name: name, size: size, manifest: batchToken == nil ? manifest : nil) else {
                    return AgentPaneReply.failure(code: "upload_refused", message: AgentChatUploadStrings.failed)
                }
                if let batchToken { guard let batch = stages.batchTarget(batchToken, name: name, size: size), mine(batch) else { return failed } }
                let token = UUID().uuidString.lowercased(), folder = root.appending(path: "staged-" + token, directoryHint: .isDirectory), file = folder.appending(path: name)
                guard await AgentPaneStageFiles.make(file, in: folder, work: work) else { return failed }
                let begun = stages.begin(name: name, size: size, batchToken: batchToken, manifest: manifest,
                                         target: Target(session: session, tab: tab), work: work, token: token) { _ in (file, folder) }
                if begun == nil { await AgentPaneStageFiles.remove(folder, work: work) }
                guard let begun else { return failed }
                var reply: [String: Any] = ["token": begun.token, "size": size, "chunkSize": AgentPaneStagedUploads<Target>.chunkBytes]
                if let batch = begun.batchToken { reply["batchToken"] = batch }
                return AgentPaneReply.success(reply)
            case .chunk(let token, let offset, let data):
                guard let received = await stages.chunk(token, offset: offset, data: data, owns: mine, work: work) else { return failed }
                return AgentPaneReply.success(["offset": received])
            case .finish(let token):
                let base = session == "new" ? root : ChatUploadFolders(root: root).chat(session)
                let moved = await stages.finish(token, owns: mine, work: work) { staged -> String? in
                    let destination = base.appending(path: UUID().uuidString.lowercased(), directoryHint: .isDirectory).appending(path: "0", directoryHint: .isDirectory).appending(path: staged.name)
                    let ok = await AgentPaneStageFiles.place(staged.file, at: destination, removing: staged.file.deletingLastPathComponent(), work: work)
                    return ok ? destination.path : nil
                }
                guard let path = moved ?? nil else { return failed }
                return AgentPaneReply.success(["path": path])
            case .cancel(let token):
                await stages.cancel(token, owns: mine, work: work)
                return AgentPaneReply.success()
            }
        }
    }

    /// Writes each file owner-only to `folder/<index>/<name>` (its own folder, so two files may share
    /// a name), with every folder owner-only too; the paths, in order.
    nonisolated static func write(_ files: [AgentPaneUpload], in folder: URL) throws -> [String] {
        let manager = FileManager.default, owner: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        // The root too, owner-only, when the chat's folder is the first under it.
        try manager.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: owner)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false, attributes: owner)
        return try files.enumerated().map { index, file in
            let parent = folder.appending(path: String(index), directoryHint: .isDirectory)
            try manager.createDirectory(at: parent, withIntermediateDirectories: false, attributes: owner)
            let url = parent.appending(path: file.name, directoryHint: .notDirectory)
            guard manager.createFile(atPath: url.path, contents: file.data, attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
            return url.path
        }
    }
}

extension AgentChatUploads {
    /// The real folders in `folder` (not a symlink or a file), by name.
    nonisolated static func realFolders(in folder: URL) -> [URL] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
        let entries = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys)) ?? []
        return entries.filter {
            let values = try? $0.resourceValues(forKeys: Set(keys))
            return values?.isDirectory == true && values?.isSymbolicLink != true
        }
    }

    /// Deletes each upload under `root` made more than ``maximumAge`` before `now` (its folder's
    /// creation date), in a chat's folder or at the top (a chat that had no session yet, and every
    /// upload from before chats had folders), and a chat folder it leaves empty; answers how many uploads went. A folder not named as the app
    /// names it, a symlink or a file is kept.
    @discardableResult
    nonisolated static func sweep(_ root: URL, now: Date) -> Int {
        let cutoff = now.addingTimeInterval(-maximumAge)
        let manager = FileManager.default
        var removed = 0
        func sweepUploads(in folder: URL) {
            for upload in realFolders(in: folder) where ChatUploadFolders.isUploadName(upload.lastPathComponent) {
                let made = (try? upload.resourceValues(forKeys: [.creationDateKey]))?.creationDate
                if let made, made < cutoff, (try? manager.removeItem(at: upload)) != nil { removed += 1 }
            }
        }
        sweepUploads(in: root)
        let chats = root.appending(path: sessions, directoryHint: .isDirectory)
        guard realFolders(in: root).contains(where: { $0.lastPathComponent == sessions }) else { return removed }
        for chat in realFolders(in: chats) where ChatUploadFolders.isSessionName(chat.lastPathComponent) {
            sweepUploads(in: chat)
            // rmdir(2) refuses a folder that is not empty: an upload written into it meanwhile stays.
            _ = rmdir(chat.path)
        }
        return removed
    }

    /// ``sweep(_:now:)`` of ``root`` off the main thread (at launch).
    static func sweepInBackground() {
        guard let root else { return }
        // task-owner: one sweep of the Chat Uploads folder; nothing waits for it
        Task.detached(priority: .utility) { sweep(root, now: Date()) }
    }
}

/// A local chat upload's failure text, shown in the composer. Keys live in Resources/Cloud.xcstrings
/// beside the Cloud chat upload's.
enum AgentChatUploadStrings {
    static var failed: String {
        String(localized: "chat.upload.localFailed", defaultValue: "Couldn't save the file on this Mac.", table: "Cloud", bundle: .module.inAppLanguage)
    }
}
