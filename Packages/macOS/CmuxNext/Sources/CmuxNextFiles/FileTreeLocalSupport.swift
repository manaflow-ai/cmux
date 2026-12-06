import CmuxNextCompat
public import Foundation

/// Checked local directory listing, relative path containment, and user-facing error text for the
/// Files page (`FileTreePageProvider`), kept in the `CmuxNextFiles` domain package.
public nonisolated struct FileTreeLocalSupport {
    public nonisolated init() {}
    /// Inline reads stay below Chromium's 4 MiB page-bridge frame limit; larger files offer Open in Tab.
    public static let maximumInlineBytes = 2 * 1024 * 1024
    private static let maximumInspectedEntries = 4_000
    private static let maximumReturnedEntries = 500

    public struct DirectoryEntry: Sendable, Equatable {
        public let name: String
        public let isDirectory: Bool

        public init(name: String, isDirectory: Bool) {
            self.name = name
            self.isDirectory = isDirectory
        }
    }

    public struct DirectoryListing: Sendable, Equatable {
        public let entries: [DirectoryEntry]
        public let truncated: Bool

        public init(entries: [DirectoryEntry], truncated: Bool) {
            self.entries = entries
            self.truncated = truncated
        }
    }

    public enum PathError: Error, Sendable, Equatable {
        case missing
        case outsideRoot
    }

    /// Resolves `path` ('/'-separated, "" for root) inside `folder`, running local symlink checks off main.
    public static func resolveOffMain(_ path: String?, in folder: URL, onMachine: Bool) async throws -> URL {
        if onMachine { return try resolve(path, in: folder, onMachine: true) }
        return try await Task.detached(priority: .userInitiated) {
            try resolve(path, in: folder, onMachine: false)
        }.value
    }

    /// `path` ('/'-separated, "" for the folder itself) inside `folder`; anything that could leave it
    /// (absolute, `..`, `.`, empty components, NUL, or a symlink pointing outside) is refused; `onMachine`, by spelling alone.
    public static func resolve(_ path: String?, in folder: URL, onMachine: Bool = false) throws -> URL {
        guard let path else { throw PathError.missing }
        guard !path.isEmpty else { return folder }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !path.contains("\u{0}"), parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw PathError.outsideRoot
        }
        if onMachine { return parts.reduce(folder) { $0.appendingPathComponent(String($1), isDirectory: false) } }
        let target = parts.reduce(folder) { $0.appendingPathComponent(String($1)) }
        let root = realPath(folder)
        let real = realPath(target)
        guard real == root || real.hasPrefix(root.hasSuffix("/") ? root : root + "/") else {
            throw PathError.outsideRoot
        }
        return target
    }

    private static func realPath(_ url: URL) -> String {
        var existing = url.standardizedFileURL
        var missing: [String] = []
        while (try? FileManager.checked.attributesOfItem(atPath: existing.path)) == nil, existing.pathComponents.count > 1 {
            missing.insert(existing.lastPathComponent, at: 0)
            existing.deleteLastPathComponent()
        }
        return missing.reduce(existing.resolvingSymlinksInPath()) { $0.appendingPathComponent($1) }.path
    }

    /// Lists a local directory off the main actor using checked blocking seams, bounded and cancellable.
    public static func listLocalDirectory(_ directory: URL) async throws -> DirectoryListing {
        let task = Task.detached(priority: .userInitiated) {
            let keys: [URLResourceKey] = [.isDirectoryKey, .nameKey]
            let urls = try FileManager.checked.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys, options: [.skipsPackageDescendants])
            let ignored: Set<String> = [".git", ".DS_Store"]
            var items: [DirectoryEntry] = []
            items.reserveCapacity(min(urls.count, Self.maximumReturnedEntries))
            var truncated = false
            for (index, url) in urls.enumerated() {
                if index & 63 == 0 { try Task.checkCancellation() }
                if items.count >= Self.maximumInspectedEntries {
                    truncated = true
                    break
                }
                let name = url.lastPathComponent
                if ignored.contains(name) { continue }
                let isDir = (try? url.blockingResourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                items.append(DirectoryEntry(name: name, isDirectory: isDir))
            }
            try Task.checkCancellation()
            items.sort {
                if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
            if items.count > Self.maximumReturnedEntries { truncated = true }
            return DirectoryListing(entries: Array(items.prefix(Self.maximumReturnedEntries)), truncated: truncated)
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    public static func userMessage(for error: any Error, fallback: String) -> String {
        if let openError = error as? FileOpenFailure {
            switch openError {
            case .notFound: return "The file no longer exists."
            case .notFile: return "Cannot open a folder as a file."
            case .tooLarge: return "The file is too large to open inline."
            case .unavailable: return fallback
            }
        }
        if let saveError = error as? FileSaveFailure {
            switch saveError {
            case .readOnly: return "This file is read-only."
            case .conflict: return "The file changed on disk. Reopen to see the latest version."
            case .deleted: return "The file was removed from disk."
            case .failed: return fallback
            }
        }
        return fallback
    }
}
