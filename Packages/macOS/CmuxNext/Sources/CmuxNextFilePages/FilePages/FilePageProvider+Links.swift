import CmuxNextFiles; import CmuxNextFilesUI
import CmuxNextPages
import CmuxNextSettings
import Foundation

/// Link targets and the `[[` completion list of a file page: relative to the tab's own file,
/// symlinks resolved before every folder check. The file system work (symlink resolution, the
/// folder listing, the existence checks) runs off the main actor; the page state it feeds
/// (`linked`, the granted folders) stays on it.
extension FilePageProvider {
    /// The real path of a relative link target of the tab's file, inside its folder or a workspace root.
    nonisolated static func target(_ relative: String, from base: URL, roots: FileWorkspaceRoots?) -> URL? {
        guard !relative.isEmpty, !relative.hasPrefix("/"), !relative.contains("\u{0}") else { return nil }
        let real = base.deletingLastPathComponent().appending(path: relative).standardizedFileURL.resolvingSymlinksInPath()
        let folder = base.deletingLastPathComponent().path
        guard real.path.hasPrefix(folder + "/") || roots?.contains(real.path) == true else { return nil }
        return real
    }

    /// `from` (links resolved) must be the tab's file.
    nonisolated static func linkBase(from: URL, file: URL?) throws -> URL {
        guard let file, from.resolvingSymlinksInPath() == file else { throw PageError.invalidParams("from is not this page's file") }
        return file
    }

    func listFiles(_ params: JSONValue) async throws -> JSONValue {
        let from = try path(params["from"])
        let prefix = params["prefix"]?.stringValue ?? ""
        let entries = try await Self.listEntries(from: from, file: file, prefix: prefix)
        return ["entries": .array(entries.map(JSONValue.string))]
    }

    /// The `[[` completion entries under `prefix`: folders first, then names in Finder order, at
    /// most `listLimit`.
    @concurrent nonisolated static func listEntries(from: URL, file: URL?, prefix: String) async throws -> [String] {
        let base = try linkBase(from: from, file: file)
        guard !prefix.hasPrefix("/"), !prefix.split(separator: "/").contains("..") else { return [] }
        let folderPart = prefix.lastIndex(of: "/").map { String(prefix[...$0]) } ?? ""
        let start = String(prefix.dropFirst(folderPart.count)).lowercased()
        // Symlinks resolved before the folder check: a link in the folder may point anywhere.
        let root = LocalFilePageFiles.resolved(base.deletingLastPathComponent())
        let directory = folderPart.isEmpty ? root : LocalFilePageFiles.resolved(root.appending(path: folderPart, directoryHint: .isDirectory))
        guard directory.path == root.path || directory.path.hasPrefix(root.path + "/") else { return [] }
        let names: [String] = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        // Typed steps: the one chain took 0.4 s to type-check on Xcode 26.6.
        let shown: [String] = names.filter { (name: String) -> Bool in
            !name.hasPrefix(".") && name != "node_modules" && name.lowercased().hasPrefix(start)
        }
        let entries: [(name: String, isDirectory: Bool)] = shown.map { (name: String) -> (name: String, isDirectory: Bool) in
            var isDirectory: ObjCBool = false
            FileManager.default.fileExists(atPath: directory.appending(path: name).path, isDirectory: &isDirectory)
            return (name, isDirectory.boolValue)
        }
        let ordered = entries.sorted { (a: (name: String, isDirectory: Bool), b: (name: String, isDirectory: Bool)) -> Bool in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
        return ordered.prefix(listLimit).map { (entry: (name: String, isDirectory: Bool)) -> String in
            "\(folderPart)\(entry.name)\(entry.isDirectory ? "/" : "")"
        }
    }

    /// What `resolveLinks` found for each relative path, and the real paths of the Markdown files
    /// among them (the caller grants those inside a granted folder).
    @concurrent nonisolated static func resolve(_ relatives: [String], from: URL, file: URL?,
                                                roots: FileWorkspaceRoots?) async throws -> (links: [String: JSONValue], markdown: [String]) {
        let base = try linkBase(from: from, file: file)
        var links: [String: JSONValue] = [:]
        var markdown: [String] = []
        for relative in relatives {
            guard let real = target(relative, from: base, roots: roots) else {
                links[relative] = ["exists": false]
                continue
            }
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: real.path, isDirectory: &isDirectory) else {
                links[relative] = ["exists": false, "path": .string(real.path)]
                continue
            }
            let kind = isDirectory.boolValue ? "directory" : FilePageKind.isMarkdown(real) ? "markdown" : "file"
            if kind == "markdown" { markdown.append(real.path) }
            links[relative] = ["exists": true, "path": .string(real.path), "kind": .string(kind)]
        }
        return (links, markdown)
    }

    /// Whether `url` exists, off the main actor.
    @concurrent nonisolated private static func exists(_ url: URL) async -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    func openLink(_ params: JSONValue, host: any FilePageHosting, userGesture: Bool) async throws {
        guard let href = params["href"]?.stringValue else { throw PageError.invalidParams("href is required") }
        if kind == .markdown, params["kind"]?.stringValue == "file" {
            // A file link names a path on the file's machine; only this Mac's open from here.
            guard files.isLocal else { throw PageError(code: kind.op("forbidden"), message: try path(params["target"]).path) }
            let target = canonical(try path(params["target"]))
            // A stat can hang on a network or sleeping volume: never on the main actor.
            guard await Self.exists(target) else { throw PageError(code: kind.op("not_found"), message: target.path) }
            // Inside a granted document's folder (links resolved): opens. Anything else asks,
            // naming the resolved path; a refused or unshown sheet refuses the link.
            if !inGrantedFolder(target) {
                guard await host.confirmOpen(target, userGesture: userGesture) else { throw PageError.cancelled }
                userChose(target)
            }
            return host.openFile(target)
        }
        if params["kind"]?.stringValue == "app" {
            // A cmux deep link opens inside the app or not at all; it never reaches the system.
            guard let url = URL(string: href), host.openAppLink(url) else {
                throw PageError.invalidParams("not a cmux link this app opens")
            }
            return
        }
        guard let url = URL(string: href), let scheme = url.scheme?.lowercased(),
              ["http", "https", "mailto", "tel"].contains(scheme) else {
            throw PageError.invalidParams("links open only http(s), mailto: and tel:")
        }
        host.openExternal(url)
    }

    func resolveLinks(_ params: JSONValue, host: any FilePageHosting) async throws -> JSONValue {
        let from = try path(params["from"])
        var relatives: [String] = []
        for case .string(let relative) in (params["paths"]?.arrayValue ?? []).prefix(500) { relatives.append(relative) }
        // The symlink resolution and existence checks run off the main actor; the grants stay here.
        let found = try await Self.resolve(relatives, from: from, file: file, roots: host.roots)
        for path in found.markdown where inGrantedFolder(URL(fileURLWithPath: path)) { linked.insert(path) }
        return ["links": .object(found.links)]
    }
}
