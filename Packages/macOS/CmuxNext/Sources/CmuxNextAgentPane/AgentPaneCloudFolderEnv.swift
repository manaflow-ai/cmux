import CmuxNextCompat
import Foundation

/// A Cloud chat's environment variables (the composer's Cloud options, EnvVarsSection.tsx), in two scopes:
///
/// - `folder`: names the chat's local folder sets in its `.env` files (``files``). The page sees names only
///   (`cloud.folderEnv.read`); a start names the ones picked by `secretRef` `folder:<file>#<NAME>`, and the
///   app reads each value from that file on this Mac when it delivers them, sealed to the chat's machine
///   (CloudHandlers+FolderEnv.swift). A value never enters the page, the start request, the platform or a log.
/// - `dependency`: the plain variables of a Cloud environment the chat depends on (another repository's,
///   `cloud.environment.list`), already stored on the platform and shown in Settings; `secretRef`
///   `env:<environment id>` says where it came from. An environment's secrets stay edge-routed by host and are
///   never variables here.
public nonisolated enum AgentPaneCloudFolderEnv {
    /// The files read, in order; a later file's value wins, as dotenv loaders layer `.env.local` over `.env`.
    public static let files = [".env", ".env.local"]
    /// The largest file read; a bigger one is skipped whole.
    public static let maxFileBytes = 256 * 1024
    /// The most names one folder offers.
    public static let maxNames = 200

    /// One name the folder sets: the file that sets it last, and whether its name looks like a credential
    /// (the section then marks it as a secret; every folder value is delivered sealed either way).
    public nonisolated struct Entry: Equatable, Sendable {
        public var name: String
        public var file: String
        public var secret: Bool
        public init(name: String, file: String, secret: Bool) {
            self.name = name
            self.file = file
            self.secret = secret
        }
    }

    /// `[A-Za-z_][A-Za-z0-9_]*`, at most 128 bytes: an environment name. The machine's own refusals
    /// (`CloudMachineSecrets.isName`) apply again at delivery.
    public static func isName(_ name: String) -> Bool {
        guard let first = name.utf8.first, name.utf8.count <= 128 else { return false }
        let letter = { (b: UInt8) in (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || b == 95 }
        return letter(first) && name.utf8.allSatisfy { letter($0) || ($0 >= 48 && $0 <= 57) }
    }

    private static let secretWords = ["KEY", "SECRET", "TOKEN", "PASSWORD", "PASSWD", "PASS", "PRIVATE", "CREDENTIAL",
                                      "AUTH", "DSN", "COOKIE", "SESSION", "SIGNING", "SALT", "CERT"]
    /// Whether a name looks like a credential: a word of ``secretWords`` in it, or a URL that usually holds a
    /// password (`DATABASE_URL`, `REDIS_URL`, ...).
    public static func looksSecret(_ name: String) -> Bool {
        let upper = name.uppercased()
        let words = upper.split(separator: "_").map(String.init)
        if words.contains(where: { word in secretWords.contains { word.hasPrefix($0) } }) { return true }
        return upper.hasSuffix("_URL") && ["DATABASE", "DB", "POSTGRES", "MYSQL", "REDIS", "MONGO", "AMQP"].contains { upper.contains($0) }
    }

    /// The `NAME=value` pairs a `.env` text sets, read without running anything (the Rust `cmux-vault-e2e`
    /// `dotenv` rules, short form): `export NAME=value`, single-quoted (literal), double-quoted (`\n`, `\t`,
    /// `\"`, `\\`), unquoted (a ` #` ends it, spaces trimmed). Blank lines, `#` comments, lines that are none of
    /// these and names that are not names are skipped. `${OTHER}` is kept as written.
    public static func parse(_ text: String) -> [(name: String, value: String)] {
        var out: [(name: String, value: String)] = []
        var lines = text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false)[...]
        while let raw = lines.popFirst() {
            var line = raw.drop(while: { $0 == " " || $0 == "\t" })
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("export ") { line = line.dropFirst("export ".count).drop(while: { $0 == " " }) }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let name = line[..<eq].trimmingCharacters(in: .whitespaces)
            guard isName(name) else { continue }
            var rest = line[line.index(after: eq)...].drop(while: { $0 == " " || $0 == "\t" })
            if rest.hasPrefix("'") {
                rest = rest.dropFirst()
                guard let end = rest.firstIndex(of: "'") else { continue }
                out.append((name, String(rest[..<end])))
            } else if rest.hasPrefix("\"") {
                // A double-quoted value may span lines until its closing quote.
                var body = String(rest.dropFirst())
                var closed: String?
                while closed == nil {
                    if let value = closingDoubleQuote(body) { closed = value; break }
                    guard let next = lines.popFirst() else { break }
                    body += "\n" + next
                }
                if let closed { out.append((name, closed)) }
            } else {
                var value = String(rest)
                if let hash = value.range(of: " #") { value = String(value[..<hash.lowerBound]) }
                out.append((name, value.trimmingCharacters(in: .whitespaces)))
            }
        }
        return out
    }

    /// The unescaped value up to the first unescaped `"` in `body`, nil when it has none.
    private static func closingDoubleQuote(_ body: String) -> String? {
        var value = "", escaped = false
        for c in body {
            if escaped {
                switch c {
                case "n": value.append("\n")
                case "t": value.append("\t")
                case "r": value.append("\r")
                default: value.append(c)
                }
                escaped = false
            } else if c == "\\" {
                escaped = true
            } else if c == "\"" {
                return value
            } else {
                value.append(c)
            }
        }
        return nil
    }

    /// The text of `file` in `folder`; nil when it is missing, not a regular file, a link, or too big.
    static func read(_ file: String, in folder: URL) -> String? {
        let url = folder.appendingPathComponent(file, isDirectory: false)
        guard let values = try? url.blockingResourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true, values.isSymbolicLink != true, (values.fileSize ?? 0) <= maxFileBytes,
              let data = try? Data(blockingContentsOf: url) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// The names `folder`'s ``files`` set (names only), each once with the file that sets it last, in the
    /// order first seen; nil when `folder` is not an absolute directory.
    public static func entries(in folder: String) -> (files: [String], entries: [Entry])? {
        guard let url = directory(folder) else { return nil }
        var found: [String] = [], order: [String] = [], byName: [String: Entry] = [:]
        for file in files {
            guard let text = read(file, in: url) else { continue }
            found.append(file)
            for (name, _) in parse(text) {
                if byName[name] == nil {
                    guard order.count < maxNames else { continue }
                    order.append(name)
                }
                byName[name] = Entry(name: name, file: file, secret: looksSecret(name))
            }
        }
        return (found, order.compactMap { byName[$0] })
    }

    /// The values of `names` as `folder`'s ``files`` set them (the later file wins), for a delivery only; names
    /// the folder does not set are left out.
    public static func values(in folder: String, names: [String]) -> [(name: String, value: String)] {
        guard let url = directory(folder) else { return [] }
        var byName: [String: String] = [:]
        for file in files { for (name, value) in parse(read(file, in: url) ?? "") { byName[name] = value } }
        var seen = Set<String>()
        return names.compactMap { name in
            guard seen.insert(name).inserted, let value = byName[name] else { return nil }
            return (name, value)
        }
    }

    private static func directory(_ folder: String) -> URL? {
        guard folder.hasPrefix("/") else { return nil }
        let url = URL(fileURLWithPath: folder, isDirectory: true).standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.checked.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
        return url
    }

    /// `cloud.folderEnv.read {cwd}`'s answer: `{files: [...], variables: [{name, file, secret}]}`.
    public static func answer(_ found: (files: [String], entries: [Entry])) -> [String: Any] {
        ["files": found.files,
                "variables": found.entries.map { ["name": $0.name, "file": $0.file, "secret": $0.secret] as [String: Any] }]
    }
}

/// `cloud.folderEnv.read {cwd}`: the names the chat's folder sets (``AgentPaneCloudFolderEnv``). Passive: it
/// answers names only.
public nonisolated struct AgentPaneCloudFolderEnvRequest: Equatable, Sendable {
    public static let methods: Set<String> = ["cloud.folderEnv.read"]
    public let cwd: String

    public init?(method: String, params: [String: Any]?) {
        guard Self.methods.contains(method), let cwd = params?["cwd"] as? String, cwd.hasPrefix("/") else { return nil }
        self.cwd = cwd
    }

    /// The reply the page reads, the files read off the main actor; `folder_unreadable` when `cwd` is not a
    /// directory.
    public func reply() async -> [String: Any] {
        let cwd = cwd
        let found = await Task.detached(priority: .userInitiated) { AgentPaneCloudFolderEnv.entries(in: cwd) }.value
        guard let found else { return AgentPaneReply.failure(code: "folder_unreadable", message: "folder_unreadable") }
        return AgentPaneReply.success(AgentPaneCloudFolderEnv.answer(found))
    }
}

/// One `envVars` entry of `cloud.startChat` (cloudOptions/types.ts `CloudOptionsState.envVars`), checked.
public nonisolated struct AgentPaneCloudEnvVar: Equatable, Sendable {
    public nonisolated enum Source: Equatable, Sendable {
        /// Read at delivery from the chat's folder: `folder:<file>#<NAME>`.
        case folder(file: String)
        /// A dependency environment's plain variable, its value carried.
        case dependency(environment: String?, value: String)
    }

    public var name: String
    public var source: Source

    public init(name: String, source: Source) {
        self.name = name
        self.source = source
    }

    /// The most entries one start carries.
    public static let maxEntries = 200

    /// The entries of `envVars`; a malformed entry is dropped, never guessed. A folder entry that carries a
    /// `value` is dropped too: folder values are read here, never taken from the page.
    public static func decode(_ raw: Any?) -> [AgentPaneCloudEnvVar] {
        guard let list = raw as? [[String: Any]] else { return [] }
        var out: [AgentPaneCloudEnvVar] = [], seen = Set<String>()
        for item in list.prefix(maxEntries) {
            guard let name = item["name"] as? String, AgentPaneCloudFolderEnv.isName(name),
                  let scope = item["scope"] as? String else { continue }
            let ref = item["secretRef"] as? String
            let entry: AgentPaneCloudEnvVar
            switch scope {
            case "folder":
                guard item["value"] == nil, let ref, let file = folderFile(ref, name: name) else { continue }
                entry = .init(name: name, source: .folder(file: file))
            case "dependency":
                guard let value = item["value"] as? String, !value.contains("\n"), !value.contains("\0") else { continue }
                let environment = ref.flatMap { $0.hasPrefix("env:") ? String($0.dropFirst(4)) : nil }
                entry = .init(name: name, source: .dependency(environment: environment, value: value))
            default:
                continue
            }
            // The last entry for a name wins, as the section's own list would show it.
            if !seen.insert(name).inserted { out.removeAll { $0.name == name } }
            out.append(entry)
        }
        return out
    }

    /// The file of `folder:<file>#<NAME>` when it is one of ``AgentPaneCloudFolderEnv/files`` and names `name`.
    static func folderFile(_ ref: String, name: String) -> String? {
        guard ref.hasPrefix("folder:"), let hash = ref.lastIndex(of: "#") else { return nil }
        let file = String(ref[ref.index(ref.startIndex, offsetBy: 7)..<hash])
        let refName = String(ref[ref.index(after: hash)...])
        return refName == name && AgentPaneCloudFolderEnv.files.contains(file) ? file : nil
    }

    /// The values to deliver: dependency values first, then the folder's (a folder value wins for a name both
    /// set, as the local folder is what the person runs with). Folder names the folder no longer sets are left
    /// out.
    public static func values(_ vars: [AgentPaneCloudEnvVar], cwd: String?) -> [(name: String, value: String)] {
        var ordered: [String] = [], byName: [String: String] = [:]
        func put(_ name: String, _ value: String) {
            if byName[name] == nil { ordered.append(name) }
            byName[name] = value
        }
        for v in vars { if case .dependency(_, let value) = v.source { put(v.name, value) } }
        let folderNames = vars.compactMap { v -> String? in if case .folder = v.source { return v.name }; return nil }
        if let cwd, !folderNames.isEmpty {
            for (name, value) in AgentPaneCloudFolderEnv.values(in: cwd, names: folderNames) where !value.contains("\n") {
                put(name, value)
            }
        }
        return ordered.compactMap { name in byName[name].map { (name, $0) } }
    }
}
