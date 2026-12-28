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
        let fast: Bool? = text.utf8.withContiguousStorageIfAvailable { buf -> Bool in
            let n = buf.count
            guard n >= 7 && n <= 40 else { return false }
            var hasLetter = false
            for b in buf {
                if (b &- 0x30) < 10 { continue }
                if (b &- 0x61) < 6 { hasLetter = true; continue }
                return false
            }
            return hasLetter
        }
        if let fast { return fast }
        return (7...40).contains(text.count) && text.allSatisfy { $0.isASCII && $0.isHexDigit && !$0.isUppercase }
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
        if let fast: String = host.utf8.withContiguousStorageIfAvailable({ buf in
            let n = buf.count
            if BrowserUTF8FastPaths.equalsLowerASCII(buf, start: 0, end: n, "bitbucket.org") { return "/commits/" }
            if BrowserUTF8FastPaths.equalsLowerASCII(buf, start: 0, end: n, "gitlab.com")
                || BrowserUTF8FastPaths.hasPrefixLowerASCII(buf, start: 0, end: n, "gitlab.") {
                return "/-/commit/"
            }
            return "/commit/"
        }) {
            return fast
        }
        let host = host.lowercased()
        if host == "bitbucket.org" { return "/commits/" }
        if host == "gitlab.com" || host.hasPrefix("gitlab.") { return "/-/commit/" }
        return "/commit/"
    }

    /// The web page of a remote URL as `git` stores it: `git@github.com:o/r.git`,
    /// `ssh://git@github.com/o/r`, `https://user:token@github.com/o/r.git`. An `http(s)` remote
    /// keeps its scheme and port (`https://git.example.com:8443/o/r`); an SSH or Git remote's port
    /// is its transport's, so its page is plain `https`. Nil for a local path or a remote with no
    /// owner and name.
    public static func webBase(remote: String) -> URL? {
        if let fast = fastASCIIWebBase(remote: remote) { return fast }
        var text = remote.trimmingCharacters(in: .whitespaces)
        var host: String, path: String
        var scheme = "https", port = ""
        if let separator = text.range(of: "://") {
            let given = text[..<separator.lowerBound].lowercased()
            guard ["https", "http", "ssh", "git", "git+ssh", "ssh+git"].contains(given) else { return nil }
            text = String(text[separator.upperBound...])
            guard let slash = text.firstIndex(of: "/") else { return nil }
            host = String(text[..<slash])
            path = String(text[text.index(after: slash)...])
            if let at = host.lastIndex(of: "@") { host = String(host[host.index(after: at)...]) }
            if let colon = host.lastIndex(of: ":") {
                let number = host[host.index(after: colon)...]
                if given == "https" || given == "http" {
                    guard !number.isEmpty, number.count <= 5, number.allSatisfy(\.isASCII), number.allSatisfy(\.isNumber) else { return nil }
                    port = ":" + number
                }
                host = String(host[..<colon])
            }
            if given == "http" { scheme = "http" }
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
        return URL(string: "\(scheme)://\(host.lowercased())\(port)/\(parts.joined(separator: "/"))")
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
                        let target = BrowserUTF8FastPaths.trimHorizontalWhitespace(String(line.dropFirst("gitdir:".count)))
                        git = URL(fileURLWithPath: target, isDirectory: true, relativeTo: folder).standardizedFileURL
                    }
                    common = git
                    if let shared = try? String(contentsOf: git.appendingPathComponent("commondir"), encoding: .utf8) {
                        common = URL(fileURLWithPath: BrowserUTF8FastPaths.trimWhitespace(shared), isDirectory: true,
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
                let line = BrowserUTF8FastPaths.trimHorizontalWhitespace(String(raw))
                if line.hasPrefix("[") {
                    section = line.hasPrefix("[remote \"") && line.hasSuffix("\"]")
                        ? String(line.dropFirst("[remote \"".count).dropLast(2)) : nil
                } else if let section, let equals = line.firstIndex(of: "="),
                          BrowserUTF8FastPaths.equalsLowerASCII(BrowserUTF8FastPaths.trimHorizontalWhitespace(String(line[..<equals])), "url") {
                    remotes.append((section, Self.configValue(line[line.index(after: equals)...])))
                }
            }
            let ordered = remotes.filter { $0.name == "origin" } + remotes.filter { $0.name != "origin" }
            return ordered.lazy.compactMap { TerminalCommitLink.webBase(remote: $0.url) }.first
        }

        /// A `git config` value as `git` reads it: double quotes removed (with `\"` and `\\`
        /// inside them), and a `#` or `;` outside quotes starting a comment.
        static func configValue(_ raw: Substring) -> String {
            var value = "", quoted = false, escaped = false
            for character in BrowserUTF8FastPaths.trimHorizontalWhitespace(String(raw)) {
                if escaped { value.append(character); escaped = false; continue }
                switch character {
                case "\\": escaped = true
                case "\"": quoted.toggle()
                case "#" where !quoted, ";" where !quoted: return BrowserUTF8FastPaths.trimHorizontalWhitespace(value)
                default: value.append(character)
                }
            }
            return BrowserUTF8FastPaths.trimHorizontalWhitespace(value)
        }

        /// The one full object name starting with `prefix`, from the loose objects and the pack
        /// indexes (and their alternates); nil for none or more than one.
        func object(_ prefix: String, fileManager: FileManager) -> String? {
            var stores = [common.appendingPathComponent("objects")]
            if let alternates = try? String(contentsOf: stores[0].appendingPathComponent("info/alternates"), encoding: .utf8) {
                for raw in alternates.split(whereSeparator: \.isNewline) {
                    let line = BrowserUTF8FastPaths.trimHorizontalWhitespace(String(raw))
                    guard !line.isEmpty, !line.hasPrefix("#") else { continue }
                    stores.append(URL(fileURLWithPath: line, isDirectory: true, relativeTo: stores[0]).standardizedFileURL)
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
            let validCount: Int? = data.withUnsafeBytes { raw -> Int? in
                let bytes = raw.bindMemory(to: UInt8.self)
                guard bytes.count >= 8 + 1024,
                      bytes[0] == 0xFF, bytes[1] == 0x74, bytes[2] == 0x4F, bytes[3] == 0x63,
                      bytes[4] == 0, bytes[5] == 0, bytes[6] == 0, bytes[7] == 2 else { return nil }
                let total = Int(Self.uint32(bytes, at: 8 + 255 * 4))
                guard bytes.count >= 8 + 1024 + total * 20 else { return nil }
                // Every bucket's end within the names, never before the last one's: a damaged index
                // would otherwise send the search past the end of the file.
                var previous = 0
                for bucket in 0..<256 {
                    let end = Int(Self.uint32(bytes, at: 8 + bucket * 4))
                    guard end >= previous, end <= total else { return nil }
                    previous = end
                }
                return total
            }
            guard let validCount else { return nil }
            self.data = data
            self.count = validCount
        }

        /// Up to `limit` names that start with the hex `prefix`.
        func names(withPrefix prefix: String, limit: Int) -> [String] {
            var nibbles: [UInt8] = []
            nibbles.reserveCapacity(prefix.utf8.count)
            for b in prefix.utf8 {
                guard let v = BrowserUTF8FastPaths.hexValue(b) else { return [] }
                nibbles.append(v)
            }
            guard nibbles.count >= 2 else { return [] }
            return data.withUnsafeBytes { raw -> [String] in
                let bytes = raw.bindMemory(to: UInt8.self)
                let first = Int(nibbles[0] << 4 | nibbles[1])
                var low = first == 0 ? 0 : Int(Self.uint32(bytes, at: 8 + (first - 1) * 4))
                var high = Int(Self.uint32(bytes, at: 8 + first * 4))
                // The first name not below the prefix (padded with zero nibbles).
                while low < high {
                    let middle = (low + high) >> 1
                    if Self.compare(bytes, index: middle, nibbles: nibbles) < 0 { low = middle + 1 } else { high = middle }
                }
                var names: [String] = []
                var index = low
                while index < count, names.count < limit, Self.compare(bytes, index: index, nibbles: nibbles) == 0 {
                    names.append(Self.name(bytes, index: index))
                    index += 1
                }
                return names
            }
        }

        /// The name at `index` against the prefix: negative below it, zero starting with it.
        @inline(__always)
        private static func compare(_ bytes: UnsafeBufferPointer<UInt8>, index: Int, nibbles: [UInt8]) -> Int {
            let base = 8 + 1024 + index * 20
            for position in 0..<nibbles.count {
                let byte = bytes[base + (position >> 1)]
                let value = (position & 1) == 0 ? (byte >> 4) : (byte & 0x0F)
                let target = nibbles[position]
                if value != target { return value < target ? -1 : 1 }
            }
            return 0
        }

        private static let hexDigits: [UInt8] = [
            0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37,
            0x38, 0x39, 0x61, 0x62, 0x63, 0x64, 0x65, 0x66,
        ]

        private static func name(_ bytes: UnsafeBufferPointer<UInt8>, index: Int) -> String {
            let base = 8 + 1024 + index * 20
            return String(unsafeUninitializedCapacity: 40) { buffer in
                for offset in 0..<20 {
                    let byte = bytes[base + offset]
                    buffer[offset * 2] = Self.hexDigits[Int(byte >> 4)]
                    buffer[offset * 2 + 1] = Self.hexDigits[Int(byte & 0x0F)]
                }
                return 40
            }
        }

        @inline(__always)
        private static func uint32(_ bytes: UnsafeBufferPointer<UInt8>, at offset: Int) -> UInt32 {
            (UInt32(bytes[offset]) << 24)
                | (UInt32(bytes[offset + 1]) << 16)
                | (UInt32(bytes[offset + 2]) << 8)
                | UInt32(bytes[offset + 3])
        }
    }
}
