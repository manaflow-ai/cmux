import CmuxMobileAgentChat
import CmuxMobileModel
import Foundation

/// The whole Mac's folders from a phone, as the Mac's own New Chat folder picker reads them, and a
/// new agent chat in any of them:
/// - a folder: acpmux `_acpmux/directories {path, hidden, cursor, limit, files}`, one directory per
///   request, read, sorted and paged by acpmux; an older acpmux answers `directories` (its
///   subfolders' paths, sorted) and no pages;
/// - New Chat Here: the chat's acpmux session in that folder (``startAgentSession(_:cwd:macID:)``,
///   the same start every new chat from this phone takes), then `create-workspace` and
///   `new-conversation-tab {workspace}`, as Open in New Workspace does.
extension LiveWorkspaceCreationBackend: MacFolderBrowsing {
    /// A folder page's size: a screen and a half of rows, so the next page is read while scrolling.
    nonisolated static let folderPageSize = 200

    public func canBrowseFolders(on macID: String) -> Bool {
        canManage(on: macID) && acpmux?.isReady == true
    }

    public func folderPage(_ path: String?, hidden: Bool, cursor: String?, on macID: String) async throws -> MacFolderPage {
        let acpmux = try await readyAcpmux(macID)
        var params: [String: JSONValue] = [
            "hidden": .bool(hidden), "files": .bool(true), "limit": .number(Double(Self.folderPageSize)),
        ]
        if let path, !path.isEmpty { params["path"] = .string(path) }
        if let cursor { params["cursor"] = .string(cursor) }
        let reply: JSONValue
        do {
            reply = try await acpmux.request("_acpmux/directories", .object(params), timeout: .seconds(20))
        } catch let error as AcpmuxConnection.RPCError where error.code == -32601 {
            throw WorkspaceCreationError(Self.foldersUnavailable, isForPerson: true)
        } catch let error as AcpmuxConnection.RPCError {
            throw WorkspaceCreationError(error.message, isForPerson: true)
        } catch where AcpmuxHub.isChannelFailure(error) {
            throw ConnectionInterrupted()
        }
        // A page is up to `folderPageSize` entries: read off the main thread.
        return try await Task.detached(priority: .userInitiated) {
            guard let page = Self.folderPage(reply, hidden: hidden) else {
                throw WorkspaceCreationError("The Mac didn't list that folder")
            }
            return page
        }.value
    }

    /// The Mac's acpmux doesn't let this phone list its folders: an older Mac, or this phone's
    /// Full access is off in the Mac's Settings > Mobile.
    nonisolated static let foldersUnavailable =
        "Your Mac doesn't let this iPhone browse its folders. Update cmux on the Mac, and turn on Full access for this iPhone in its Settings > Mobile."

    /// A `_acpmux/directories` reply as a page; an older acpmux's `directories` (paths) are folders.
    nonisolated static func folderPage(_ reply: JSONValue, hidden: Bool) -> MacFolderPage? {
        guard let path = reply["path"]?.stringValue, !path.isEmpty else { return nil }
        let entries: [MacFolderEntry]
        if let listed = reply["entries"]?.arrayValue {
            entries = listed.compactMap { value in
                guard let entryPath = value["path"]?.stringValue, !entryPath.isEmpty else { return nil }
                let name = value["name"]?.stringValue ?? (entryPath as NSString).lastPathComponent
                let kind = MacFolderEntry.Kind(rawValue: value["kind"]?.stringValue ?? "") ?? .file
                return MacFolderEntry(path: entryPath, name: name, kind: kind,
                                      hidden: value["hidden"] == .bool(true) || name.hasPrefix("."))
            }
        } else {
            // An older acpmux: every subfolder, hidden ones too, sorted, in one answer.
            entries = (reply["directories"]?.arrayValue ?? []).compactMap { value -> MacFolderEntry? in
                guard let entryPath = value.stringValue, !entryPath.isEmpty else { return nil }
                let name = (entryPath as NSString).lastPathComponent
                return MacFolderEntry(path: entryPath, name: name, kind: .folder, hidden: name.hasPrefix("."))
            }.filter { hidden || !$0.hidden }
        }
        let parent = reply["parent"]?.stringValue.flatMap { $0.isEmpty || path == "/" ? nil : $0 }
        return MacFolderPage(path: path, parent: parent, home: reply["home"]?.stringValue ?? "",
                             entries: entries, nextCursor: reply["nextCursor"]?.stringValue,
                             total: reply["total"]?.numberValue.map { Int($0) })
    }

    public func startChat(inFolder folder: String, start: AgentChatStart, on macID: String) async throws -> Workspace {
        guard canCreate(on: macID), let client = sync.daemon else { throw WorkspaceCreationError("Not connected") }
        guard folder.hasPrefix("/") else { throw WorkspaceCreationError("Pick a folder on the Mac") }
        let (harness, session) = try await startAgentSession(start, cwd: folder, macID: macID)
        let name = folder == "/" ? "/" : (folder as NSString).lastPathComponent
        do {
            let created = try WorkspaceSync.check(await client.request("create-workspace", params: ["name": String(name.prefix(80))]))
            let data = created["data"] as? [String: Any] ?? created
            guard let id = data["workspace"] as? Int, let key = data["key"] as? String else {
                if let key = data["key"] as? String { _ = try? await client.request("close-workspace", params: ["key": key]) }
                throw WorkspaceCreationError("The Mac didn't say which workspace it created")
            }
            do {
                try WorkspaceSync.check(await client.request("new-conversation-tab", params: [
                    "workspace": id, "agent_session": ["harness": harness, "session": session],
                ]))
            } catch {
                // An empty workspace is never left behind.
                _ = try? await client.request("close-workspace", params: ["key": key])
                throw error
            }
            let tree = try await sync.listNow()
            guard let workspace = tree.workspaces.first(where: { $0.id == key }) else {
                throw WorkspaceCreationError("The new workspace didn't appear on the Mac")
            }
            return workspace
        } catch let error as DaemonReplyError {
            throw WorkspaceCreationError(error.message)
        }
    }
}
