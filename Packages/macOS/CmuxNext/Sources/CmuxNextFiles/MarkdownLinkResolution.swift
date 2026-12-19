public import Foundation

/// Resolves relative and local `file://` absolute link targets of a Markdown file off the main actor.
/// Symlinks are resolved before every folder or workspace-root boundary check; absolute targets outside
/// both boundaries are never stat'd ahead of time and are marked `outside` so following asks the host.
public nonisolated struct MarkdownLinkResolution {
    public nonisolated init() {}
    public enum TargetKind: String, Sendable, Equatable {
        case markdown
        case file
        case directory
    }

    public struct Entry: Sendable, Equatable {
        public let exists: Bool
        public let path: String?
        public let kind: TargetKind?
        public let outside: Bool

        public init(exists: Bool, path: String? = nil, kind: TargetKind? = nil, outside: Bool = false) {
            self.exists = exists
            self.path = path
            self.kind = kind
            self.outside = outside
        }
    }

    /// The real path of a link target (relative to `base`, or an absolute local path from a
    /// `file://` link), inside `base`'s folder or a workspace root.
    public static func target(_ raw: String, from base: URL, roots: FileWorkspaceRoots?) -> URL? {
        guard !raw.isEmpty, !raw.contains("\u{0}") else { return nil }
        let candidate = raw.hasPrefix("/")
            ? URL(fileURLWithPath: raw)
            : base.deletingLastPathComponent().appending(path: raw)
        let real = candidate.standardizedFileURL.resolvingSymlinksInPath()
        let folder = base.deletingLastPathComponent().path
        let folderPrefix = folder == "/" ? "/" : folder + "/"
        guard real.path.hasPrefix(folderPrefix) || roots?.contains(real.path) == true else { return nil }
        return real
    }

    /// Resolves `paths` relative to `base` off the main actor.
    @concurrent public static func resolve(_ paths: [String], from base: URL, roots: FileWorkspaceRoots?) async -> [String: Entry] {
        var entries: [String: Entry] = [:]
        for raw in paths {
            guard let real = target(raw, from: base, roots: roots) else {
                if raw.hasPrefix("/"), !raw.contains("\u{0}") {
                    let standardized = URL(fileURLWithPath: raw).standardizedFileURL.path
                    entries[raw] = Entry(exists: false, path: standardized, outside: true)
                } else {
                    entries[raw] = Entry(exists: false)
                }
                continue
            }
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: real.path, isDirectory: &isDirectory) else {
                entries[raw] = Entry(exists: false, path: real.path)
                continue
            }
            let kind: TargetKind = isDirectory.boolValue
                ? .directory
                : ["md", "markdown"].contains(real.pathExtension.lowercased()) ? .markdown : .file
            entries[raw] = Entry(exists: true, path: real.path, kind: kind)
        }
        return entries
    }
}
