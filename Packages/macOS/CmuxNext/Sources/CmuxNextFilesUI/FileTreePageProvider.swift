public import AppKit
public import CmuxNextFiles
public import CmuxNextPageContract
public import Foundation

/// One recently opened local folder for the Files empty state and folder switcher.
public nonisolated struct FileTreeRecentFolder: Sendable, Equatable {
    public let path: String
    public let name: String
    public let openedAt: Double

    public init(path: String, name: String, openedAt: Double) {
        self.path = path
        self.name = name
        self.openedAt = openedAt
    }

    public static func merge(_ lists: [[FileTreeRecentFolder]], limit: Int = 10) -> [FileTreeRecentFolder] {
        var byPath: [String: FileTreeRecentFolder] = [:]
        for item in lists.joined() {
            if let existing = byPath[item.path], existing.openedAt >= item.openedAt { continue }
            byPath[item.path] = item
        }
        return byPath.values.sorted { $0.openedAt > $1.openedAt }.prefix(limit).map { $0 }
    }
}

/// The owner side of the Files page (`cmux.files.*`, cx-p4rt): `root`, `list`, `read`, `save`,
/// `mkdir`, `gitStatus`, `recentFolders`, `chooseFolder`, `openFolder`, `startDrag`, `open`.
/// Lives in `CmuxNextPages` so `CmuxNextApp` only wires the session host's remote git closures.
@MainActor
public final class FileTreePageProvider: PageProvider {
    private var folder: URL?
    private var folderEpoch = 0
    private var isPickingFolder = false
    private let onMachine: Bool
    private let findFiles: @MainActor () -> (any FilePageFiles)?
    private var initialFile: String?
    private let noFolderMessage: String, unavailableMessage: String
    private let listRemote: (@MainActor (URL) async throws -> Data?)?
    private let reachesThroughLink: (@MainActor (String) async -> Bool)?
    private let chooseFolder: (@MainActor (URL?) async -> URL?)?
    private let recentFolders: (@MainActor () async -> [FileTreeRecentFolder])?
    private let onFolderChanged: (@MainActor (URL) -> Void)?
    private let startDrag: (@MainActor (URL) async -> Bool)?
    private let open: @MainActor (URL) async -> String?

    public init(
        folder: URL?,
        onMachine: Bool = false,
        files: @escaping @MainActor () -> (any FilePageFiles)? = { LocalFilePageFiles() },
        initialFile: String? = nil,
        noFolderMessage: String,
        unavailableMessage: String,
        listRemote: (@MainActor (URL) async throws -> Data?)? = nil,
        reachesThroughLink: (@MainActor (String) async -> Bool)? = nil,
        chooseFolder: (@MainActor (URL?) async -> URL?)? = nil,
        recentFolders: (@MainActor () async -> [FileTreeRecentFolder])? = nil,
        onFolderChanged: (@MainActor (URL) -> Void)? = nil,
        startDrag: (@MainActor (URL) async -> Bool)? = nil,
        open: @escaping @MainActor (URL) async -> String?
    ) {
        self.folder = folder?.standardizedFileURL
        self.onMachine = onMachine
        findFiles = files
        self.initialFile = initialFile
        self.noFolderMessage = noFolderMessage
        self.unavailableMessage = unavailableMessage
        self.listRemote = listRemote
        self.reachesThroughLink = reachesThroughLink
        self.chooseFolder = chooseFolder
        self.recentFolders = recentFolders
        self.onFolderChanged = onFolderChanged
        self.startDrag = startDrag
        self.open = open
    }

    /// Presents the native macOS Finder folder sheet over `window` (falling back to a floating panel if nil).
    public static func pickLocalFolder(startingAt start: URL?, over window: NSWindow?) async -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.resolvesAliases = true
        panel.directoryURL = start
        panel.prompt = "Open"
        let host = window?.parent ?? window
        let response = if let host, host.attachedSheet == nil {
            await panel.beginSheetModal(for: host)
        } else {
            await panel.begin()
        }
        return response == .OK ? panel.url : nil
    }

    /// Switches this local tab to `url` (must be a readable local folder) and optionally sets an initial file.
    @discardableResult
    public func switchFolder(to url: URL, initialFile: String? = nil) async -> Bool {
        guard !onMachine else { return false }
        let clean = url.standardizedFileURL
        folderEpoch += 1
        let epoch = folderEpoch
        guard await FileTreeLocalSupport.isDirectory(clean), folderEpoch == epoch else { return false }
        folder = clean
        self.initialFile = initialFile
        onFolderChanged?(clean)
        return true
    }

    /// Native Finder drop target: dropping a folder switches this local tab to it; on an empty tab,
    /// dropping a file opens its parent folder and opens that file.
    public func folderDrop(reload: @escaping @MainActor () -> Void) -> PageFileDrop {
        PageFileDrop(
            accepts: { [weak self] url in
                guard let self, !self.onMachine, url.isFileURL else { return false }
                return self.folder == nil || url.hasDirectoryPath
            },
            open: { [weak self] url in
                guard let self else { return }
                let isDir = url.hasDirectoryPath
                let targetFolder = isDir ? url : url.deletingLastPathComponent()
                let revealName = isDir ? nil : url.lastPathComponent
                // task-owner: one folder switch per Finder drop; ends when the page reloads
                Task {
                    guard await self.switchFolder(to: targetFolder, initialFile: revealName) else {
                        return NSSound.beep()
                    }
                    reload()
                }
            }
        )
    }

    public func call(_ op: String, params: CmuxNextPageContract.JSONValue, context: PageCallContext) async throws -> CmuxNextPageContract.JSONValue {
        switch op {
        case "cmux.files.root":
            if let folder {
                var reply: [String: CmuxNextPageContract.JSONValue] = [
                    "folder": .string(folder.path),
                    "name": .string(folder.lastPathComponent),
                    "remote": .bool(onMachine),
                ]
                if !onMachine { reply["home"] = .string(FileManager.default.homeDirectoryForCurrentUser.path) }
                if let initialFile, !initialFile.isEmpty { reply["initialFile"] = .string(initialFile) }
                return .object(reply)
            }
            guard !onMachine else { throw PageError(code: "cmux.files.no_folder", message: noFolderMessage, retryable: false) }
            return [
                "folder": .null,
                "name": .null,
                "remote": .bool(false),
                "home": .string(FileManager.default.homeDirectoryForCurrentUser.path),
            ]
        case "cmux.files.recentFolders":
            guard !onMachine else { return ["home": .string(""), "items": .array([])] }
            let items = await (recentFolders?() ?? [])
            return [
                "home": .string(FileManager.default.homeDirectoryForCurrentUser.path),
                "items": .array(items.map {
                    ["path": .string($0.path), "name": .string($0.name), "openedAt": .number($0.openedAt)]
                }),
            ]
        case "cmux.files.chooseFolder":
            try requireUserGesture(context)
            guard !onMachine, let chooseFolder else {
                throw PageError(code: "cmux.files.unavailable", message: unavailableMessage, retryable: false)
            }
            guard !isPickingFolder else { return ["cancelled": .bool(true)] }
            isPickingFolder = true
            defer { isPickingFolder = false }
            guard let picked = await chooseFolder(folder?.deletingLastPathComponent()) else { return ["cancelled": .bool(true)] }
            guard await switchFolder(to: picked) else {
                throw PageError(code: "cmux.files.open_failed", message: unavailableMessage, retryable: false)
            }
            return ["folder": .string(picked.standardizedFileURL.path), "name": .string(picked.standardizedFileURL.lastPathComponent)]
        case "cmux.files.openFolder":
            try requireUserGesture(context)
            guard !onMachine else {
                throw PageError(code: "cmux.files.unavailable", message: unavailableMessage, retryable: false)
            }
            guard let rawPath = params["path"]?.stringValue, rawPath.hasPrefix("/"), !rawPath.contains("\u{0}") else {
                throw PageError.invalidParams("path must be an absolute folder path")
            }
            let target = URL(fileURLWithPath: rawPath, isDirectory: true).standardizedFileURL
            guard await switchFolder(to: target) else {
                throw PageError(code: "cmux.files.open_failed", message: "That folder could not be opened.", retryable: false)
            }
            return ["folder": .string(target.path), "name": .string(target.lastPathComponent)]
        case "cmux.files.startDrag":
            try requireUserGesture(context)
            guard !onMachine, let startDrag else { return ["awaited": .bool(true)] }
            let target: URL
            if let folderPath = params["folderPath"]?.stringValue, folderPath.hasPrefix("/"), !folderPath.contains("\u{0}") {
                let candidate = URL(fileURLWithPath: folderPath, isDirectory: true).standardizedFileURL
                guard await FileTreeLocalSupport.isDirectory(candidate) else { return ["awaited": .bool(true)] }
                target = candidate
            } else if let folder {
                target = try await resolveOffMain(params["path"]?.stringValue, in: folder)
            } else {
                return ["awaited": .bool(true)]
            }
            _ = await startDrag(target)
            return ["awaited": .bool(true)]
        default:
            break
        }
        guard let folder else { throw PageError(code: "cmux.files.no_folder", message: noFolderMessage, retryable: false) }
        switch op {
        case "cmux.files.list":
            return try await list(try await resolveOffMain(params["path"]?.stringValue, in: folder))
        case "cmux.files.read":
            let file = try await resolveOffMain(params["path"]?.stringValue, in: folder)
            return try await readFile(file, relativePath: params["path"]?.stringValue ?? "")
        case "cmux.files.save":
            guard let text = params["text"]?.stringValue else { throw PageError.invalidParams("text is required") }
            guard text.utf8.count <= FileTreeLocalSupport.maximumInlineBytes else {
                throw PageError(code: "cmux.files.open_failed", message: unavailableMessage, retryable: false)
            }
            let file = try await resolveOffMain(params["path"]?.stringValue, in: folder)
            return try await saveFile(file, text: text, baseHash: params["baseHash"]?.stringValue)
        case "cmux.files.mkdir":
            guard !onMachine else { throw PageError(code: "cmux.files.unavailable", message: unavailableMessage, retryable: false) }
            let dir = try await resolveOffMain(params["path"]?.stringValue, in: folder)
            guard dir.standardizedFileURL != folder.standardizedFileURL else {
                throw PageError.invalidParams("path must name a folder inside the root")
            }
            return try await createDirectory(dir)
        case "cmux.files.gitStatus":
            guard !onMachine else { return ["statuses": .object([:])] }
            let statuses = await FileTreeLocalSupport.gitStatus(in: folder)
            return ["statuses": .object(statuses.mapValues { .string($0) })]
        case "cmux.files.open":
            let file = try await resolveOffMain(params["path"]?.stringValue, in: folder)
            if let failure = await open(file) { throw PageError(code: "cmux.files.open_failed", message: failure, retryable: false) }
            return .null
        default:
            throw PageError.unknownOp(op)
        }
    }

    private func list(_ directory: URL) async throws -> CmuxNextPageContract.JSONValue {
        if let listRemote, let raw = try await listRemote(directory) {
            let reply = try CmuxNextPageContract.JSONValue.parse(raw)
            return ["entries": reply["entries"] ?? .array([]), "truncated": reply["truncated"] ?? .bool(false)]
        }
        guard !onMachine else { throw PageError(code: "cmux.files.unavailable", message: unavailableMessage, retryable: true) }
        let listing = try await FileTreeLocalSupport.listLocalDirectory(directory)
        return [
            "entries": .array(listing.entries.map { ["name": .string($0.name), "kind": .string($0.isDirectory ? "directory" : "file")] }),
            "truncated": .bool(listing.truncated),
        ]
    }

    /// The files of the tree's machine: none while it is not known, never this Mac's in their place.
    private func files() throws -> any FilePageFiles {
        guard let files = findFiles() else { throw PageError(code: "cmux.files.unavailable", message: unavailableMessage, retryable: true) }
        return files
    }

    private func rejectRemoteSymlink(_ file: URL) async throws {
        guard onMachine else { return }
        guard let reachesThroughLink, await !reachesThroughLink(file.path) else {
            throw PageError(code: "cmux.files.open_failed", message: unavailableMessage, retryable: false)
        }
    }

    private func readFile(_ file: URL, relativePath: String) async throws -> CmuxNextPageContract.JSONValue {
        try await rejectRemoteSymlink(file)
        do {
            let snap = try await files().read(file, inWorkspace: true)
            let tooLarge = snap.size > FileTreeLocalSupport.maximumInlineBytes
            let isBinary = snap.readOnlyReason == .binary || tooLarge
            var result: [String: CmuxNextPageContract.JSONValue] = [
                "path": .string(relativePath),
                "name": .string(file.lastPathComponent),
                "text": .string(isBinary ? "" : snap.text),
                "hash": .string(snap.hash),
                "size": .number(Double(snap.size)),
                "binary": .bool(isBinary),
                "readOnly": .bool(snap.readOnlyReason != nil || tooLarge),
            ]
            if let reason = tooLarge ? "too_large" : snap.readOnlyReason?.rawValue { result["readOnlyReason"] = .string(reason) }
            if !onMachine, !tooLarge, let dataUrl = await FileTreeLocalSupport.imageDataURL(for: file) {
                result["text"] = .string("")
                result["dataUrl"] = .string(dataUrl)
            }
            return .object(result)
        } catch {
            throw PageError(code: "cmux.files.open_failed", message: FileTreeLocalSupport.userMessage(for: error, fallback: unavailableMessage), retryable: false)
        }
    }

    private func createDirectory(_ directory: URL) async throws -> CmuxNextPageContract.JSONValue {
        do {
            try await FileTreeLocalSupport.createDirectory(directory)
            return .null
        } catch {
            throw PageError(code: "cmux.files.open_failed", message: FileTreeLocalSupport.userMessage(for: error, fallback: unavailableMessage), retryable: false)
        }
    }

    private func saveFile(_ file: URL, text: String, baseHash: String?) async throws -> CmuxNextPageContract.JSONValue {
        try await rejectRemoteSymlink(file)
        do {
            let saved = try await files().save(text, to: file, baseHash: baseHash, inWorkspace: true)
            return ["hash": .string(saved.hash), "written": .bool(saved.written)]
        } catch {
            throw PageError(code: "cmux.files.open_failed", message: FileTreeLocalSupport.userMessage(for: error, fallback: unavailableMessage), retryable: false)
        }
    }

    private func requireUserGesture(_ context: PageCallContext) throws {
        guard context.userGesture || context.isConfirmedUser else {
            throw PageError(code: PageNativeOp.userOnlyCode, message: "Only you can start this, with a click or key in the page.")
        }
    }

    private func resolveOffMain(_ path: String?, in folder: URL) async throws -> URL {
        do { return try await FileTreeLocalSupport.resolveOffMain(path, in: folder, onMachine: onMachine) }
        catch FileTreeLocalSupport.PathError.missing { throw PageError.invalidParams("path is required") }
        catch { throw PageError.invalidParams("path must be relative to the folder") }
    }

    public nonisolated static func resolve(_ path: String?, in folder: URL, onMachine: Bool = false) throws -> URL {
        do { return try FileTreeLocalSupport.resolve(path, in: folder, onMachine: onMachine) }
        catch FileTreeLocalSupport.PathError.missing { throw PageError.invalidParams("path is required") }
        catch { throw PageError.invalidParams("path must be relative to the folder") }
    }
}
