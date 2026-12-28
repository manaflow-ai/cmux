public import Foundation

/// Turns what a person types in Go to Folder (Cmd+Shift+G) into a place.
///
/// Accepts `~`, `~/x`, absolute paths, paths relative to the current
/// folder, `file://` URLs and quoted or backslash-escaped paths pasted from
/// a terminal. A path to a file goes to its folder with the file selected.
public struct GoToFolderResolver: Sendable {
    /// Where the typed path lands.
    public struct Destination: Sendable, Equatable {
        /// The folder to show.
        public let folder: URL
        /// The item to select in it (when the path named a file).
        public let select: URL?
    }

    private let home: URL
    private let fileExists: @Sendable (String) -> (exists: Bool, isFolder: Bool)

    /// Makes a resolver.
    /// - Parameters:
    ///   - home: What `~` means. Defaults to the person's home folder.
    ///   - fileExists: The file-system probe (a seam for tests).
    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                fileExists: @escaping @Sendable (String) -> (exists: Bool, isFolder: Bool) = { path in
                    var isDir: ObjCBool = false
                    let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDir)
                    return (exists, isDir.boolValue)
                }) {
        self.home = home
        self.fileExists = fileExists
    }

    /// The absolute URL `text` names, relative to `current`; nil for empty text.
    public func url(for text: String, relativeTo current: URL) -> URL? {
        var path = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if path.count >= 2, let first = path.first, first == path.last, first == "'" || first == "\"" {
            path = String(path.dropFirst().dropLast())
        }
        if path.hasPrefix("file://"), let url = URL(string: path), url.isFileURL { return url.standardizedFileURL }
        if path.contains("\\") { path = Self.unescapeShell(path) }
        guard !path.isEmpty else { return nil }
        if path == "~" { return home }
        if path.hasPrefix("~/") { return home.appendingPathComponent(String(path.dropFirst(2))).standardizedFileURL }
        if path.hasPrefix("/") { return URL(fileURLWithPath: path).standardizedFileURL }
        return current.appendingPathComponent(path).standardizedFileURL
    }

    /// Where `text` goes, or nil when nothing is there.
    public func resolve(_ text: String, relativeTo current: URL) -> Destination? {
        guard let url = url(for: text, relativeTo: current) else { return nil }
        let probe = fileExists(url.path)
        guard probe.exists else { return nil }
        if probe.isFolder { return Destination(folder: url, select: nil) }
        return Destination(folder: url.deletingLastPathComponent(), select: url)
    }

    /// Completions for the last path part of `text` from `names` (the
    /// children of the folder before it), case-insensitive, in name order.
    public func completions(for text: String, names: [String]) -> [String] {
        let scanner = FilePathFastScanner()
        let rawPrefix = text.hasSuffix("/") ? "" : scanner.lastPathComponent(of: text)
        let asciiPrefix: [UInt8]? = rawPrefix.utf8.withContiguousStorageIfAvailable { bytes -> [UInt8]? in
            guard scanner.isASCII(bytes) else { return nil }
            guard !bytes.isEmpty, let base = bytes.baseAddress else { return [] }
            return [UInt8](unsafeUninitializedCapacity: bytes.count) { dst, initializedCount in
                for i in 0..<bytes.count {
                    let b = base[i]
                    dst[i] = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
                }
                initializedCount = bytes.count
            }
        } ?? nil
        let foldedPrefix: String = if let asciiPrefix {
            String(decoding: asciiPrefix, as: UTF8.self)
        } else {
            rawPrefix.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        }
        let allowHidden = foldedPrefix.hasPrefix(".")
        var matched: [(name: String, key: FileNameSortKey)] = []
        if let asciiPrefix {
            asciiPrefix.withUnsafeBufferPointer { pin in
                for name in names {
                    if !allowHidden && name.utf8.first == 0x2E { continue }
                    if let hit = scanner.hasASCIIFoldedPrefix(name, lowercasedPrefix: pin) {
                        if hit { matched.append((name, FileNameSortKey(name))) }
                    } else if name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).hasPrefix(foldedPrefix) {
                        matched.append((name, FileNameSortKey(name)))
                    }
                }
            }
        } else {
            for name in names {
                if !allowHidden && name.utf8.first == 0x2E { continue }
                if name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).hasPrefix(foldedPrefix) {
                    matched.append((name, FileNameSortKey(name)))
                }
            }
        }
        matched.sort { $0.key < $1.key }
        return matched.map(\.name)
    }

    private static func unescapeShell(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.utf8.count)
        var escaping = false
        for character in text {
            if escaping { out.append(character); escaping = false } else if character == "\\" { escaping = true } else { out.append(character) }
        }
        return out
    }
}
