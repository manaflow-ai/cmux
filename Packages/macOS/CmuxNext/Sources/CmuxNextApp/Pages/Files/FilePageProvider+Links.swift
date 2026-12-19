import CmuxNextFiles
import CmuxNextPages
import CmuxNextSettings
import Foundation

/// Link resolution, link opening and `[[` completion for a file page. File-system work runs off
/// the main actor (``MarkdownLinkResolution``); page grants (`linked`, `documents`) stay here.
extension FilePageProvider {
    nonisolated static func linkBase(from: URL, file: URL?) throws -> URL {
        guard let file, from.resolvingSymlinksInPath() == file else { throw PageError.invalidParams("from is not this page's file") }
        return file
    }

    @concurrent nonisolated private static func exists(_ url: URL) async -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    func openLink(_ params: JSONValue, host: any FilePageHosting, userGesture: Bool) async throws {
        guard let href = params["href"]?.stringValue else { throw PageError.invalidParams("href is required") }
        if kind == .markdown, params["kind"]?.stringValue == "file" {
            guard files.isLocal else { throw PageError(code: kind.op("forbidden"), message: try path(params["target"]).path) }
            let target = canonical(try path(params["target"]))
            if !inGrantedFolder(target) {
                guard await host.confirmOpen(target, userGesture: userGesture) else { throw PageError.cancelled }
                guard await Self.exists(target) else { throw PageError(code: kind.op("not_found"), message: target.path) }
                userChose(target)
            } else {
                guard await Self.exists(target) else { throw PageError(code: kind.op("not_found"), message: target.path) }
            }
            return host.openFile(target)
        }
        if params["kind"]?.stringValue == "app" {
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
        let base = try Self.linkBase(from: try path(params["from"]), file: file)
        var requested: [String] = []
        for case .string(let entry) in (params["paths"]?.arrayValue ?? []).prefix(500) { requested.append(entry) }
        let entries = await MarkdownLinkResolution.resolve(requested, from: base, roots: host.roots)
        var links: [String: JSONValue] = [:]
        for (raw, entry) in entries {
            var obj: [String: JSONValue] = ["exists": .bool(entry.exists)]
            if let resolvedPath = entry.path { obj["path"] = .string(resolvedPath) }
            if let entryKind = entry.kind { obj["kind"] = .string(entryKind.rawValue) }
            if entry.outside { obj["outside"] = true }
            if entry.exists, entry.kind == .markdown, let resolvedPath = entry.path {
                if inGrantedFolder(URL(fileURLWithPath: resolvedPath)) {
                    linked.insert(resolvedPath)
                } else {
                    obj["outside"] = true
                }
            }
            links[raw] = .object(obj)
        }
        return ["links": .object(links)]
    }

    func listFiles(_ params: JSONValue) async throws -> JSONValue {
        let from = try path(params["from"])
        let prefix = params["prefix"]?.stringValue ?? ""
        let entries = try await Self.listEntries(from: from, file: file, prefix: prefix)
        return ["entries": .array(entries.map(JSONValue.string))]
    }

    @concurrent nonisolated static func listEntries(from: URL, file: URL?, prefix: String) async throws -> [String] {
        let base = try linkBase(from: from, file: file)
        guard !prefix.hasPrefix("/"), !prefix.split(separator: "/").contains("..") else { return [] }
        let folderPart = prefix.lastIndex(of: "/").map { String(prefix[...$0]) } ?? ""
        let start = String(prefix.dropFirst(folderPart.count)).lowercased()
        let root = LocalFilePageFiles.resolved(base.deletingLastPathComponent())
        let directory = folderPart.isEmpty ? root : LocalFilePageFiles.resolved(root.appending(path: folderPart, directoryHint: .isDirectory))
        guard directory.path == root.path || directory.path.hasPrefix(root.path + "/") else { return [] }
        let names: [String] = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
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
}
