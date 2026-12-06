import CmuxNextAgentPane
import CmuxNextDaemon
import CmuxNextFiles
import CmuxNextPages
import CmuxNextSettings
import Foundation

/// The owner side of the Files page (`cmux.files.*`, cx-p4rt), for one tab's folder: `root` (the
/// folder), `list {path}` (one folder's children through the session host's `git.files.list`: in a
/// repository ignored files never show; any other folder lists from the disk), `read {path}`,
/// `save {path, text, baseHash?}` and `open {path}` (a file in the file pages). `path` is relative
/// to the tab's folder; the page never names a file outside it, and a machine's folder (`onMachine`)
/// is never looked up here.
@MainActor
final class FileTreePageProvider: PageProvider {
    private let folder: URL?, onMachine: Bool
    private let link: AgentPaneGitLink?
    private let files: any FilePageFiles
    private let open: @MainActor (URL) async -> String?

    init(folder: URL?, link: AgentPaneGitLink?, onMachine: Bool = false,
         files: any FilePageFiles = LocalFilePageFiles(),
         open: @escaping @MainActor (URL) async -> String?) {
        self.folder = folder; self.link = link; self.onMachine = onMachine; self.files = files; self.open = open
    }

    func call(_ op: String, params: CmuxNextSettings.JSONValue, context: PageCallContext) async throws -> CmuxNextSettings.JSONValue {
        guard let folder else { throw PageError(code: "cmux.files.no_folder", message: FileTreeStrings.noFolder, retryable: false) }
        switch op {
        case "cmux.files.root":
            return ["folder": .string(folder.path), "name": .string(folder.lastPathComponent)]
        case "cmux.files.list":
            return try await list(Self.resolve(params["path"]?.stringValue, in: folder, onMachine: onMachine))
        case "cmux.files.read":
            let file = try Self.resolve(params["path"]?.stringValue, in: folder, onMachine: onMachine)
            return try await readFile(file, relativePath: params["path"]?.stringValue ?? "")
        case "cmux.files.save":
            let file = try Self.resolve(params["path"]?.stringValue, in: folder, onMachine: onMachine)
            guard let text = params["text"]?.stringValue else { throw PageError.invalidParams("text is required") }
            return try await saveFile(file, text: text, baseHash: params["baseHash"]?.stringValue)
        case "cmux.files.open":
            let file = try Self.resolve(params["path"]?.stringValue, in: folder, onMachine: onMachine)
            if let failure = await open(file) { throw PageError(code: "cmux.files.open_failed", message: failure, retryable: false) }
            return .null
        default:
            throw PageError.unknownOp(op)
        }
    }

    private func list(_ directory: URL) async throws -> CmuxNextSettings.JSONValue {
        if let link {
            do {
                let reply = try await CmuxNextSettings.JSONValue.parse(link.read("git.files.list", params: ["path": .string(directory.path)]))
                return ["entries": reply["entries"] ?? .array([]), "truncated": reply["truncated"] ?? .bool(false)]
            } catch is AgentPaneGitFailure {
                if onMachine { throw PageError(code: "cmux.files.unavailable", message: FileTreeStrings.unavailable, retryable: true) }
            }
        }
        guard !onMachine else { throw PageError(code: "cmux.files.unavailable", message: FileTreeStrings.unavailable, retryable: true) }
        return try await Self.listLocalDirectory(directory)
    }

    private nonisolated static func listLocalDirectory(_ directory: URL) async throws -> CmuxNextSettings.JSONValue {
        try await Task.detached(priority: .userInitiated) {
            let keys: [URLResourceKey] = [.isDirectoryKey, .nameKey]
            let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys, options: [.skipsPackageDescendants])
            let ignored: Set<String> = [".git", ".DS_Store"]
            var items: [(name: String, isDir: Bool)] = []
            items.reserveCapacity(min(urls.count, 500))
            for url in urls {
                let name = url.lastPathComponent
                if ignored.contains(name) { continue }
                let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                items.append((name, isDir))
            }
            items.sort {
                if $0.isDir != $1.isDir { return $0.isDir }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
            let truncated = items.count > 500
            let entries: [CmuxNextSettings.JSONValue] = items.prefix(500).map {
                ["name": .string($0.name), "kind": .string($0.isDir ? "directory" : "file")]
            }
            return ["entries": .array(entries), "truncated": .bool(truncated)]
        }.value
    }

    private func readFile(_ file: URL, relativePath: String) async throws -> CmuxNextSettings.JSONValue {
        do {
            let snap = try await files.read(file, inWorkspace: true)
            let isBinary = snap.readOnlyReason == .binary
            var result: [String: CmuxNextSettings.JSONValue] = [
                "path": .string(relativePath),
                "name": .string(file.lastPathComponent),
                "text": .string(isBinary ? "" : snap.text),
                "hash": .string(snap.hash),
                "size": .number(Double(snap.size)),
                "binary": .bool(isBinary),
                "readOnly": .bool(snap.readOnlyReason != nil),
            ]
            if let reason = snap.readOnlyReason { result["readOnlyReason"] = .string(reason.rawValue) }
            return .object(result)
        } catch {
            throw PageError(code: "cmux.files.open_failed", message: error.localizedDescription, retryable: false)
        }
    }

    private func saveFile(_ file: URL, text: String, baseHash: String?) async throws -> CmuxNextSettings.JSONValue {
        do {
            let saved = try await files.save(text, to: file, baseHash: baseHash, inWorkspace: true)
            return ["hash": .string(saved.hash), "written": .bool(saved.written)]
        } catch {
            throw PageError(code: "cmux.files.open_failed", message: error.localizedDescription, retryable: false)
        }
    }

    /// `path` ('/'-separated, "" for the folder itself) inside `folder`; anything that could leave it
    /// (absolute, `..`, `.`, empty components, NUL, or a symlink pointing outside) is refused; `onMachine`, by spelling alone.
    nonisolated static func resolve(_ path: String?, in folder: URL, onMachine: Bool = false) throws -> URL {
        guard let path else { throw PageError.invalidParams("path is required") }
        guard !path.isEmpty else { return folder }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !path.contains("\u{0}"), parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw PageError.invalidParams("path must be relative to the folder")
        }
        if onMachine { return parts.reduce(folder) { $0.appendingPathComponent(String($1), isDirectory: false) } }
        let target = parts.reduce(folder) { $0.appendingPathComponent(String($1)) }
        let root = realPath(folder)
        let real = realPath(target)
        guard real == root || real.hasPrefix(root.hasSuffix("/") ? root : root + "/") else {
            throw PageError.invalidParams("path must be relative to the folder")
        }
        return target
    }

    /// `url` with its symlinks resolved. Foundation drops `/private` (macOS's `/tmp`, `/var`) only for
    /// a path that exists, so a missing tail (a file just deleted) joins its nearest existing folder.
    private nonisolated static func realPath(_ url: URL) -> String {
        var existing = url.standardizedFileURL
        var missing: [String] = []
        while (try? FileManager.default.attributesOfItem(atPath: existing.path)) == nil, existing.pathComponents.count > 1 {
            missing.insert(existing.lastPathComponent, at: 0)
            existing.deleteLastPathComponent()
        }
        return missing.reduce(existing.resolvingSymlinksInPath()) { $0.appendingPathComponent($1) }.path
    }
}
