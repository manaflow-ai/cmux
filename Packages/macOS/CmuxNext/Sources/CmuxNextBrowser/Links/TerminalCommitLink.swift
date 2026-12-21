public import Foundation

/// A commit hash a program printed in a terminal (`6b3e2bb`, Claude Code's and `git log
/// --oneline`'s short form, or a full SHA-1) as the page of that commit on its repository's
/// forge: `https://github.com/owner/repo/commit/<full hash>`. The hash is a link only when the
/// terminal's repository has that object and a remote on a web host, so a hex word that names
/// nothing (`deadbeef` in prose) stays text.
///
/// Reads `.git` as files (loose objects, pack indexes, `config`), never runs `git`: the link
/// filter asks under a Cmd-hover, off the main thread, and must answer in a few milliseconds.
///
/// ```swift
/// TerminalCommitLink().url(for: "6b3e2bb", cwd: "/Users/me/cmux")
/// // https://github.com/manaflow-ai/cmux/commit/6b3e2bb0…
/// ```
public nonisolated struct TerminalCommitLink: Sendable {
    public init() {}

    /// Whether `text` reads as a commit hash: 7 to 40 lowercase hex digits with a letter among
    /// them (a run of digits is a number).
    public static func isHash(_ text: String) -> Bool {
        (7...40).contains(text.count) && text.allSatisfy { $0.isASCII && $0.isHexDigit && !$0.isUppercase }
            && text.contains(where: \.isLetter)
    }

    /// The forge page of the commit `hash` names in the repository holding `cwd`, or nil: not
    /// a hash, no repository, no such object (or more than one with that prefix), or no remote
    /// on a web host.
    public func url(for hash: String, cwd: String, fileManager: FileManager = .default) -> URL? {
        guard Self.isHash(hash), let repository = Repository(containing: cwd, fileManager: fileManager),
              let base = repository.webBase(), let full = repository.object(hash, fileManager: fileManager) else { return nil }
        return URL(string: base.absoluteString + Self.commitPath(host: base.host ?? "") + full)
    }

    /// `/commit/` (GitHub, Gitea, Codeberg), `/-/commit/` (GitLab), `/commits/` (Bitbucket).
    public static func commitPath(host: String) -> String {
        let host = host.lowercased()
        if host == "bitbucket.org" { return "/commits/" }
        if host == "gitlab.com" || host.hasPrefix("gitlab.") { return "/-/commit/" }
        return "/commit/"
    }

    /// The web page of a remote URL as `git` stores it: `git@github.com:o/r.git`,
    /// `ssh://git@github.com/o/r`, `https://user:token@github.com/o/r.git`. Nil for a local
    /// path or a remote with no owner and name.
    public static func webBase(remote: String) -> URL? {
        var text = remote.trimmingCharacters(in: .whitespaces)
        var host: String, path: String
        if let scheme = text.range(of: "://") {
            guard ["https", "http", "ssh", "git", "git+ssh", "ssh+git"].contains(text[..<scheme.lowerBound].lowercased()) else { return nil }
            text = String(text[scheme.upperBound...])
            guard let slash = text.firstIndex(of: "/") else { return nil }
            host = String(text[..<slash])
            path = String(text[text.index(after: slash)...])
            if let at = host.lastIndex(of: "@") { host = String(host[host.index(after: at)...]) }
            if let colon = host.lastIndex(of: ":") { host = String(host[..<colon]) }
        } else if let colon = text.firstIndex(of: ":"), !text[..<colon].contains("/") {
            // scp form: [user@]host:owner/repo
            host = String(text[..<colon])
            path = String(text[text.index(after: colon)...])
            if let at = host.lastIndex(of: "@") { host = String(host[host.index(after: at)...]) }
        } else {
            return nil
        }
        if path.hasSuffix("/") { path.removeLast() }
        if path.hasSuffix(".git") { path.removeLast(4) }
        let parts = path.split(separator: "/")
        guard !host.isEmpty, host.contains("."), parts.count >= 2,
              (host + path).allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-._~/".contains($0)) }) else { return nil }
        return URL(string: "https://\(host.lowercased())/\(parts.joined(separator: "/"))")
    }

    /// A repository's git folders: `git` (this worktree's) and `common` (objects, config).
    struct Repository {
        var git: URL
        var common: URL

        /// The repository whose work tree holds `cwd`: the nearest `.git` folder above it, or a
        /// `.git` file naming one (`gitdir: …`, a linked worktree or submodule).
        init?(containing cwd: String, fileManager: FileManager) {
            var folder = URL(fileURLWithPath: cwd, isDirectory: true).standardizedFileURL
            for _ in 0..<64 {
                let dotGit = folder.appendingPathComponent(".git")
                var isDirectory: ObjCBool = false
                if fileManager.fileExists(atPath: dotGit.path, isDirectory: &isDirectory) {
                    if isDirectory.boolValue {
                        git = URL(fileURLWithPath: dotGit.path, isDirectory: true)
                    } else {
                        guard let text = try? String(contentsOf: dotGit, encoding: .utf8),
                              let line = text.split(whereSeparator: \.isNewline).first, line.hasPrefix("gitdir:") else { return nil }
                        let target = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
                        git = URL(fileURLWithPath: target, isDirectory: true, relativeTo: folder).standardizedFileURL
                    }
                    common = git
                    if let shared = try? String(contentsOf: git.appendingPathComponent("commondir"), encoding: .utf8) {
                        common = URL(fileURLWithPath: shared.trimmingCharacters(in: .whitespacesAndNewlines), isDirectory: true,
                                     relativeTo: git).standardizedFileURL
                    }
                    return
                }
                let parent = folder.deletingLastPathComponent()
                guard parent.path != folder.path else { return nil }
                folder = parent
            }
            return nil
        }

        /// The web page of `origin`, else of the first remote with a URL.
        func webBase() -> URL? {
            guard let config = try? String(contentsOf: common.appendingPathComponent("config"), encoding: .utf8) else { return nil }
            var remotes: [(name: String, url: String)] = []
            var section: String?
            for raw in config.split(whereSeparator: \.isNewline) {
                let line = raw.trimmingCharacters(in: .whitespaces)
                if line.hasPrefix("[") {
                    section = line.hasPrefix("[remote \"") && line.hasSuffix("\"]")
                        ? String(line.dropFirst("[remote \"".count).dropLast(2)) : nil
                } else if let section, let equals = line.firstIndex(of: "="),
                          line[..<equals].trimmingCharacters(in: .whitespaces).lowercased() == "url" {
                    remotes.append((section, line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)))
                }
            }
            let ordered = remotes.filter { $0.name == "origin" } + remotes.filter { $0.name != "origin" }
            return ordered.lazy.compactMap { TerminalCommitLink.webBase(remote: $0.url) }.first
        }

        /// The one full object name starting with `prefix`, from the loose objects and the pack
        /// indexes (and their alternates); nil for none or more than one.
        func object(_ prefix: String, fileManager: FileManager) -> String? {
            var stores = [common.appendingPathComponent("objects", isDirectory: true)]
            if let alternates = try? String(contentsOf: stores[0].appendingPathComponent("info/alternates"), encoding: .utf8) {
                stores += alternates.split(whereSeparator: \.isNewline).prefix(8).map {
                    URL(fileURLWithPath: String($0), isDirectory: true, relativeTo: stores[0]).standardizedFileURL
                }
            }
            var found = Set<String>()
            for store in stores {
                let folder = store.appendingPathComponent(String(prefix.prefix(2)))
                let rest = prefix.dropFirst(2)
                for name in (try? fileManager.contentsOfDirectory(atPath: folder.path)) ?? [] where name.count == 38 && name.hasPrefix(rest) {
                    found.insert(String(prefix.prefix(2)) + name)
                }
                let packs = store.appendingPathComponent("pack")
                for name in (try? fileManager.contentsOfDirectory(atPath: packs.path)) ?? [] where name.hasSuffix(".idx") {
                    guard let index = try? Data(contentsOf: packs.appendingPathComponent(name), options: .alwaysMapped) else { continue }
                    found.formUnion(PackIndex(index)?.names(withPrefix: prefix, limit: 2) ?? [])
                }
                if found.count > 1 { return nil }
            }
            return found.count == 1 ? found.first : nil
        }
    }

    /// A version 2 pack index (`.idx`): a fan-out table of 256 counts, then the sorted 20-byte
    /// object names.
    struct PackIndex {
        let data: Data
        let count: Int

        init?(_ data: Data) {
            guard data.count >= 8 + 1024, data.prefix(8) == Data([0xFF, 0x74, 0x4F, 0x63, 0, 0, 0, 2]) else { return nil }
            self.data = data
            count = Int(Self.uint32(data, at: 8 + 255 * 4))
            guard data.count >= 8 + 1024 + count * 20 else { return nil }
        }

        /// Up to `limit` names that start with the hex `prefix`.
        func names(withPrefix prefix: String, limit: Int) -> [String] {
            let nibbles = prefix.compactMap { $0.hexDigitValue.map(UInt8.init) }
            guard nibbles.count == prefix.count, nibbles.count >= 2 else { return [] }
            let first = Int(nibbles[0] << 4 | nibbles[1])
            var low = first == 0 ? 0 : Int(Self.uint32(data, at: 8 + (first - 1) * 4))
            var high = Int(Self.uint32(data, at: 8 + first * 4))
            // The first name not below the prefix (padded with zero nibbles).
            while low < high {
                let middle = (low + high) / 2
                if compare(middle, nibbles) < 0 { low = middle + 1 } else { high = middle }
            }
            var names: [String] = []
            var index = low
            while index < count, names.count < limit, compare(index, nibbles) == 0 {
                names.append(name(index))
                index += 1
            }
            return names
        }

        /// The name at `index` against the prefix: negative below it, zero starting with it.
        private func compare(_ index: Int, _ nibbles: [UInt8]) -> Int {
            let base = data.startIndex + 8 + 1024 + index * 20
            for (position, nibble) in nibbles.enumerated() {
                let byte = data[base + position / 2]
                let value = position.isMultiple(of: 2) ? byte >> 4 : byte & 0x0F
                if value != nibble { return value < nibble ? -1 : 1 }
            }
            return 0
        }

        private func name(_ index: Int) -> String {
            let base = data.startIndex + 8 + 1024 + index * 20
            return data[base..<base + 20].map { String(format: "%02x", $0) }.joined()
        }

        private static func uint32(_ data: Data, at offset: Int) -> UInt32 {
            let base = data.startIndex + offset
            return data[base..<base + 4].reduce(0) { $0 << 8 | UInt32($1) }
        }
    }
}
