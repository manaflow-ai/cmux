public import CmuxNextFiles
public import CmuxNextSettings
public import Foundation

/// The owner side of the Files page (`cmux.files.*`, cx-p4rt): `root`, `list`, `read`, `save`, `open`.
/// Lives in `CmuxNextPages` so `CmuxNextApp` only wires the session host's remote git closures.
@MainActor
public final class FileTreePageProvider: PageProvider {
    private let folder: URL?, onMachine: Bool
    private let files: any FilePageFiles
    private let noFolderMessage: String, unavailableMessage: String
    private let listRemote: (@MainActor (URL) async throws -> String?)?
    private let reachesThroughLink: (@MainActor (String) async -> Bool)?
    private let open: @MainActor (URL) async -> String?

    public init(
        folder: URL?,
        onMachine: Bool = false,
        files: any FilePageFiles = LocalFilePageFiles(),
        noFolderMessage: String,
        unavailableMessage: String,
        listRemote: (@MainActor (URL) async throws -> String?)? = nil,
        reachesThroughLink: (@MainActor (String) async -> Bool)? = nil,
        open: @escaping @MainActor (URL) async -> String?
    ) {
        self.folder = folder
        self.onMachine = onMachine
        self.files = files
        self.noFolderMessage = noFolderMessage
        self.unavailableMessage = unavailableMessage
        self.listRemote = listRemote
        self.reachesThroughLink = reachesThroughLink
        self.open = open
    }

    public func call(_ op: String, params: CmuxNextSettings.JSONValue, context: PageCallContext) async throws -> CmuxNextSettings.JSONValue {
        guard let folder else { throw PageError(code: "cmux.files.no_folder", message: noFolderMessage, retryable: false) }
        switch op {
        case "cmux.files.root":
            return ["folder": .string(folder.path), "name": .string(folder.lastPathComponent)]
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
        case "cmux.files.open":
            let file = try await resolveOffMain(params["path"]?.stringValue, in: folder)
            if let failure = await open(file) { throw PageError(code: "cmux.files.open_failed", message: failure, retryable: false) }
            return .null
        default:
            throw PageError.unknownOp(op)
        }
    }

    private func list(_ directory: URL) async throws -> CmuxNextSettings.JSONValue {
        if let listRemote, let raw = try await listRemote(directory) {
            let reply = try CmuxNextSettings.JSONValue.parse(Data(raw.utf8))
            return ["entries": reply["entries"] ?? .array([]), "truncated": reply["truncated"] ?? .bool(false)]
        }
        guard !onMachine else { throw PageError(code: "cmux.files.unavailable", message: unavailableMessage, retryable: true) }
        let listing = try await FileTreeLocalSupport.listLocalDirectory(directory)
        return [
            "entries": .array(listing.entries.map { ["name": .string($0.name), "kind": .string($0.isDirectory ? "directory" : "file")] }),
            "truncated": .bool(listing.truncated),
        ]
    }

    private func rejectRemoteSymlink(_ file: URL) async throws {
        guard onMachine else { return }
        guard let reachesThroughLink, await !reachesThroughLink(file.path) else {
            throw PageError(code: "cmux.files.open_failed", message: unavailableMessage, retryable: false)
        }
    }

    private func readFile(_ file: URL, relativePath: String) async throws -> CmuxNextSettings.JSONValue {
        try await rejectRemoteSymlink(file)
        do {
            let snap = try await files.read(file, inWorkspace: true)
            let tooLarge = snap.size > FileTreeLocalSupport.maximumInlineBytes
            let isBinary = snap.readOnlyReason == .binary || tooLarge
            var result: [String: CmuxNextSettings.JSONValue] = [
                "path": .string(relativePath),
                "name": .string(file.lastPathComponent),
                "text": .string(isBinary ? "" : snap.text),
                "hash": .string(snap.hash),
                "size": .number(Double(snap.size)),
                "binary": .bool(isBinary),
                "readOnly": .bool(snap.readOnlyReason != nil || tooLarge),
            ]
            if let reason = tooLarge ? "too_large" : snap.readOnlyReason?.rawValue { result["readOnlyReason"] = .string(reason) }
            return .object(result)
        } catch {
            throw PageError(code: "cmux.files.open_failed", message: FileTreeLocalSupport.userMessage(for: error, fallback: unavailableMessage), retryable: false)
        }
    }

    private func saveFile(_ file: URL, text: String, baseHash: String?) async throws -> CmuxNextSettings.JSONValue {
        try await rejectRemoteSymlink(file)
        do {
            let saved = try await files.save(text, to: file, baseHash: baseHash, inWorkspace: true)
            return ["hash": .string(saved.hash), "written": .bool(saved.written)]
        } catch {
            throw PageError(code: "cmux.files.open_failed", message: FileTreeLocalSupport.userMessage(for: error, fallback: unavailableMessage), retryable: false)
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
