import CmuxNextCompat
public import Foundation

/// Where a Cmd-clicked terminal link goes (cx-do47).
public nonisolated enum TerminalLinkTarget: Equatable, Sendable {
    /// A URL with a scheme, or a web host typed without one (`localhost:3000/docs`, `docs.rs/serde`).
    case url(URL)
    /// A file or folder that exists.
    case file(URL, isDirectory: Bool)
}

/// Resolves the text Ghostty matched under a Cmd-click (cx-do47). Programs print paths in
/// prose: `is ready: ~/Desktop/reply.md.`, `"build-fleet/ORG-BACKUP.md",`, `src/app.ts:3:5`.
/// The surrounding quotes and trailing punctuation go, as does a `:line:col`; a relative path
/// resolves against the terminal's directory, then the git root above it. Only a path that
/// exists is a link. Text without a scheme is a web link only when its host is localhost, an
/// IP address with a port, or a name under a real top-level domain, so `build-fleet/x.md`
/// never opens https://build-fleet/x.md. A commit hash of the terminal's repository is its
/// forge page (``TerminalCommitLink``).
public nonisolated struct TerminalLinkResolver: Sendable {
    /// A resolver; it holds nothing (the file system and host names arrive per call).
    public init() {}

    /// The target of `text`, or nil when it is no link (a path that exists nowhere, a bogus
    /// host). Reads the file system: call it off the main thread.
    public func resolve(_ text: String, cwd: String?, allowsLocalFiles: Bool = true,
                        localHostNames: Set<String>? = nil, fileManager: FileManager = .default,
                        isTopLevelDomain: (String) -> Bool = { $0.isTopLevelDomain }) -> TerminalLinkTarget? {
        let trimmed = trim(text)
        guard safeTerminalText(trimmed) else { return nil }
        var cachedHostNames = localHostNames
        func resolveHostNames() -> Set<String> {
            if let existing = cachedHostNames { return existing }
            let computed = localFileHostNames()
            cachedHostNames = computed
            return computed
        }
        if hasScheme(trimmed), let url = URL(string: trimmed) {
            if url.isFileURL {
                guard allowsLocalFiles, safeTerminalURL(url), localFile(url, hostNames: resolveHostNames) else { return nil }
                return existing(url.path, fileManager: fileManager)
            }
            guard !Self.containsWhitespace(trimmed),
                  safeTerminalURL(url), webURL(url) else { return nil }
            return .url(url)
        }
        guard allowsLocalFiles else {
            return safeWebURL(trimmed, isTopLevelDomain: isTopLevelDomain).map(TerminalLinkTarget.url)
        }
        let path = withoutLocation(trimmed)
        let resolvedCWD = cwd.flatMap { directory($0, hostNames: resolveHostNames) }
        if let target = resolveLocalPath(path, cwd: resolvedCWD, fileManager: fileManager) {
            return target
        }
        // A commit hash (`6b3e2bb`) of the terminal's repository: its page on the forge.
        if TerminalCommitLink.isHash(trimmed), let folder = resolvedCWD,
           let page = TerminalCommitLink().url(for: trimmed, cwd: folder, fileManager: fileManager) {
            return .url(page)
        }
        return safeWebURL(trimmed, isTopLevelDomain: isTopLevelDomain).map(TerminalLinkTarget.url)
    }

    /// The paths `text` may name on another machine (#25581, a Cloud workspace's terminal), best
    /// first: an absolute path as printed, else the path under `cwd` (the shell's folder there, a
    /// `file://` URL of any host). Empty for a URL, `~` (that machine's home is not known here) or
    /// text that is no path. Reads nothing: the machine says which exists.
    public func remoteCandidates(_ text: String, cwd: String?) -> [String] {
        let trimmed = trim(text)
        guard safeTerminalText(trimmed), !hasScheme(trimmed) else { return [] }
        let path = withoutLocation(trimmed)
        guard !path.isEmpty, !path.hasPrefix("~"), !path.contains("\u{0}") else { return [] }
        if path.hasPrefix("/") { return [Self.lexical(path)] }
        let folder: String? = if let cwd, cwd.hasPrefix("/") {
            cwd
        } else if let cwd, let url = URL(string: cwd), url.isFileURL, url.path.hasPrefix("/") {
            url.path
        } else {
            nil
        }
        guard let folder else { return [] }
        return [Self.lexical(folder + "/" + path)]
    }

    /// An absolute path of another machine, tidied as text: empty and `.` components dropped, `..`
    /// removes the component before it (never above `/`), no trailing `/`. Nothing of this Mac is
    /// read: `NSString.standardizingPath` resolves `..` through this Mac's symlinks and drops
    /// `/private` when that path exists here, which is this Mac's disk, not the VM's.
    private static func lexical(_ path: String) -> String {
        if let fast = fastLexical(path) { return fast }
        var parts: [Substring] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            switch part {
            case ".": continue
            case "..": _ = parts.popLast()
            default: parts.append(part)
            }
        }
        return "/" + parts.joined(separator: "/")
    }

    private static let openers: Set<Character> = ["\"", "'", "`", "“", "‘", "<", "[", "{", "("]
    private static let closers: Set<Character> = ["\"", "'", "`", "”", "’", ">", "]", "}", ".", ",", ";", ":", "!", "?"]

    /// `text` without surrounding quotes and brackets and trailing punctuation; a closing
    /// parenthesis stays when it closes one in the text (`wiki/Foo_(bar)`).
    public func trim(_ text: String) -> String {
        if let fast = Self.fastTrim(text) { return fast }
        var value = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))
        while let first = value.first, Self.openers.contains(first) { value.removeFirst() }
        while let last = value.last {
            let unbalanced = last == ")" && value.count(where: { $0 == "(" }) < value.count(where: { $0 == ")" })
            guard Self.closers.contains(last) || unbalanced else { break }
            value.removeLast()
        }
        return String(value)
    }

    /// `mailto:`, `https://`; not `localhost:3000` or `app.ts:3` (a port or a line).
    private func hasScheme(_ text: String) -> Bool {
        if let fast = Self.fastHasScheme(text) { return fast }
        guard let colon = text.firstIndex(of: ":"), let first = text.first, first.isASCII, first.isLetter else { return false }
        let scheme = text[..<colon]
        guard scheme.count > 1, scheme.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "+.-".contains($0)) }) else { return false }
        return text[text.index(after: colon)...].first.map { !$0.isNumber } ?? false
    }

    /// The `:line` or `:line:col` after a printed path (`src/app.ts:3:5` is line 3, column 5),
    /// as surrounding quotes and punctuation are trimmed; nil without one, or for a URL.
    public func location(_ text: String) -> (line: Int, column: Int?)? {
        let trimmed = trim(text)
        guard !hasScheme(trimmed) else { return nil }
        if let fast = Self.fastLocation(trimmed) { return fast }
        var numbers: [Int] = []
        var value = Substring(trimmed)
        for _ in 0..<2 {
            guard let colon = value.lastIndex(of: ":"), colon != value.startIndex else { break }
            let digits = value[value.index(after: colon)...]
            guard !digits.isEmpty, digits.count < 10, digits.allSatisfy({ $0.isASCII && $0.isNumber }), let number = Int(digits) else { break }
            numbers.insert(number, at: 0)
            value = value[..<colon]
        }
        guard let line = numbers.first, line > 0 else { return nil }
        return (line, numbers.count > 1 ? numbers[1] : nil)
    }

    /// `path` without a trailing `:line` or `:line:col`.
    private func withoutLocation(_ path: String) -> String {
        if let fast = Self.fastWithoutLocation(path) { return fast }
        var value = Substring(path)
        for _ in 0..<2 {
            guard let colon = value.lastIndex(of: ":"), colon != value.startIndex else { break }
            let digits = value[value.index(after: colon)...]
            guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { break }
            value = value[..<colon]
        }
        return String(value)
    }

    /// Resolves an absolute, `~`-relative, or `cwd`-relative path; only walks parent directories
    /// for `.git` when the path does not exist directly under `cwd`.
    private func resolveLocalPath(_ path: String, cwd: String?, fileManager: FileManager) -> TerminalLinkTarget? {
        if path.hasPrefix("~") {
            return existing((path as NSString).expandingTildeInPath, fileManager: fileManager)
        }
        if path.hasPrefix("/") {
            return existing(path, fileManager: fileManager)
        }
        guard let cwd else { return nil }
        if let direct = existing((cwd as NSString).appendingPathComponent(path), fileManager: fileManager) {
            return direct
        }
        if let root = gitRoot(above: cwd, fileManager: fileManager), root != cwd {
            return existing((root as NSString).appendingPathComponent(path), fileManager: fileManager)
        }
        return nil
    }

    /// The shell's directory as a path (a `file://` URL from OSC 7 too).
    private func directory(_ cwd: String, hostNames: () -> Set<String>) -> String? {
        if cwd.hasPrefix("/") { return (cwd as NSString).standardizingPath }
        guard let url = URL(string: cwd), localFile(url, hostNames: hostNames), !url.path.isEmpty else { return nil }
        return (url.path as NSString).standardizingPath
    }

    /// File URLs from a terminal must name this Mac, never an arbitrary authority.
    private func localFile(_ url: URL, hostNames: () -> Set<String>) -> Bool {
        guard url.isFileURL, url.user == nil, url.password == nil, url.port == nil,
              url.query == nil, url.fragment == nil else { return false }
        guard let rawHost = url.host, !rawHost.isEmpty else { return true }
        return hostNames().contains(OmniboxText.fastLowercased(rawHost))
    }

    /// Host names OSC 7 emitted by a shell on this Mac may use.
    private func localFileHostNames() -> Set<String> {
        let kernel = MacName().kernelHostName().lowercased()
        var names: Set<String> = ["localhost"]
        if !kernel.isEmpty {
            names.insert(kernel)
            names.insert(kernel + ".local")
        }
        return names
    }

    /// Explicit terminal URLs are web-only and never carry credentials.
    private func webURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme,
              BrowserUTF8FastPaths.equalsLowerASCII(scheme, "http") || BrowserUTF8FastPaths.equalsLowerASCII(scheme, "https"),
              url.host?.isEmpty == false, url.user == nil, url.password == nil else { return false }
        return true
    }

    /// Reject invisible or control characters before URL parsing can escape them.
    private func safeTerminalText(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        let fast: Bool? = text.utf8.withContiguousStorageIfAvailable { buf -> Bool? in
            for b in buf {
                if b >= 0x80 { return nil }
                if BrowserUTF8FastPaths.isControl(b) { return false }
            }
            return true
        } ?? nil
        if let fast { return fast }
        return !text.unicodeScalars.contains { scalar in
            CharacterSet.controlCharacters.contains(scalar)
                || invisibleFormat(scalar.value)
        }
    }

    /// Percent escapes must not smuggle controls or invisible formatting past the raw check.
    private func safeTerminalURL(_ url: URL) -> Bool {
        let raw = url.absoluteString
        let hasPercent: Bool = raw.utf8.withContiguousStorageIfAvailable { buf in
            for b in buf where b == 0x25 { return true }
            return false
        } ?? true
        if !hasPercent { return safeTerminalText(raw) }
        guard let decoded = raw.removingPercentEncoding else { return false }
        return safeTerminalText(decoded)
    }

    private func invisibleFormat(_ value: UInt32) -> Bool {
        value == 0x00AD || value == 0x061C || value == 0x180E
            || (0x200B...0x200F).contains(value) || (0x202A...0x202E).contains(value)
            || (0x2060...0x2064).contains(value) || (0x2066...0x206F).contains(value)
            || value == 0xFEFF || (0xFFF9...0xFFFB).contains(value)
    }

    /// The nearest folder at or above `directory` holding `.git`.
    private func gitRoot(above directory: String, fileManager: FileManager) -> String? {
        var folder = directory
        for _ in 0..<256 {
            if fileManager.fileExists(atPath: (folder as NSString).appendingPathComponent(".git")) { return folder }
            let parent = (folder as NSString).deletingLastPathComponent
            if parent.isEmpty || parent == folder { break }
            folder = parent
        }
        return nil
    }

    private func existing(_ path: String, fileManager: FileManager) -> TerminalLinkTarget? {
        let standardized = (path as NSString).standardizingPath
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: standardized, isDirectory: &isDirectory) else { return nil }
        return .file(URL(fileURLWithPath: standardized, isDirectory: isDirectory.boolValue), isDirectory: isDirectory.boolValue)
    }

    /// `text` as a web URL when its host can be one: localhost (http), an IPv4 address with a
    /// port (http), or a dotted name whose last label is a top-level domain (https). A bare
    /// name with no path or port (`README.md`, `notes.sh`) is a file name, not a host.
    private func webURL(_ text: String, isTopLevelDomain: (String) -> Bool) -> URL? {
        if let fast = Self.fastWebURL(text, isTopLevelDomain: isTopLevelDomain) { return fast }
        guard !text.unicodeScalars.contains(where: CharacterSet.whitespacesAndNewlines.contains) else { return nil }
        let authority = text.prefix { $0 != "/" && $0 != "?" && $0 != "#" }
        guard !authority.isEmpty, !authority.contains("@") else { return nil }
        var host = authority, port: Substring?
        if let colon = authority.lastIndex(of: ":") {
            host = authority[..<colon]
            let digits = authority[authority.index(after: colon)...]
            guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            port = digits
        }
        let name = host.lowercased()
        if name == "localhost" || name.hasSuffix(".localhost") { return URL(string: "http://" + text) }
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        if labels.count == 4, labels.allSatisfy({ UInt8($0) != nil }) {
            return port == nil ? nil : URL(string: "http://" + text)
        }
        guard authority.count < text.count || port != nil || name.hasPrefix("www.") else { return nil }
        guard labels.count >= 2, let last = labels.last,
              labels.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") } }),
              isTopLevelDomain(String(last)) else { return nil }
        return URL(string: "https://" + text)
    }

    private func safeWebURL(_ text: String, isTopLevelDomain: (String) -> Bool) -> URL? {
        guard let url = webURL(text, isTopLevelDomain: isTopLevelDomain), safeTerminalURL(url) else { return nil }
        return url
    }
}
