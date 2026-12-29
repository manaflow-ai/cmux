import Foundation

/// The places macOS guards with a prompt the first time an app reads inside
/// them (LAUNCH-NO-TCC-PROMPTS): the user's Desktop, Documents, Downloads,
/// Pictures (the Photos library), Music (the Music library) and Movies,
/// iCloud Drive, cloud storage providers (`~/Library/CloudStorage`), other
/// apps' data (containers, Mail, Messages, Safari, Calendars), other volumes
/// and network volumes. Measured on macOS 27: listing or opening inside one
/// raises the prompt; a `stat` of a path does not. Scans still never look.
public nonisolated enum PrivacyFolder: String, CaseIterable, Sendable {
    case desktop, documents, downloads, pictures, music, movies, iCloudDrive, cloudStorage, appData, volumes, network

    /// The folders of this kind for the user whose home is `home`, from the one
    /// protected-folder list (cmux-tui/crates/acpmux/data/protected-folders.json).
    func roots(home: URL) -> [String] {
        ProtectedFolderEntry.inHome.filter { $0.kind == rawValue }.map { home.appending(path: $0.path).path }
            + ProtectedFolderEntry.roots.filter { $0.kind == rawValue }.map(\.path)
    }

    private struct CompiledEntry: Sendable {
        let kind: PrivacyFolder
        let isInHome: Bool
        let lowerBytes: [UInt8]
        let originalPath: String
    }

    /// Precomputed in `PrivacyFolder.allCases` priority order so matching never filters or allocates.
    private static let compiledEntries: [CompiledEntry] = {
        var entries: [CompiledEntry] = []
        for kind in allCases {
            for entry in ProtectedFolderEntry.inHome where entry.kind == kind.rawValue {
                entries.append(CompiledEntry(kind: kind, isInHome: true, lowerBytes: Array(entry.path.lowercased().utf8), originalPath: entry.path))
            }
            for entry in ProtectedFolderEntry.roots where entry.kind == kind.rawValue {
                entries.append(CompiledEntry(kind: kind, isInHome: false, lowerBytes: Array(entry.path.lowercased().utf8), originalPath: entry.path))
            }
        }
        return entries
    }()

    @inline(__always)
    private static func isASCII(_ buf: UnsafeBufferPointer<UInt8>) -> Bool {
        for b in buf where b >= 0x80 { return false }
        return true
    }

    @inline(__always)
    private static func lowerASCII(_ b: UInt8) -> UInt8 {
        (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
    }

    @inline(__always)
    private static func matchesASCII(_ path: UnsafeBufferPointer<UInt8>, offset: Int, lowerNeedle: [UInt8]) -> Bool {
        let need = lowerNeedle.count
        let end = offset + need
        guard end <= path.count else { return false }
        if end < path.count, path[end] != 0x2F { return false }
        for i in 0..<need {
            if lowerASCII(path[offset + i]) != lowerNeedle[i] { return false }
        }
        return true
    }

    @inline(__always)
    private static func isSimpleAbsoluteHomePath(_ buf: UnsafeBufferPointer<UInt8>) -> Bool {
        let count = buf.count
        guard count > 0, buf[0] == 0x2F else { return false }
        var i = 0
        while i < count {
            let b = buf[i]
            if b >= 0x80 { return false }
            if b == 0x2F {
                if i + 1 < count, buf[i + 1] == 0x2F { return false }
                if i + 1 < count, buf[i + 1] == 0x2E {
                    if i + 2 == count || buf[i + 2] == 0x2F { return false }
                    if buf[i + 2] == 0x2E && (i + 3 == count || buf[i + 3] == 0x2F) { return false }
                }
            }
            i += 1
        }
        return true
    }

    private static func matchASCII(path: String, homePath: String) -> PrivacyFolder?? {
        var pathCopy = path
        var homeCopy = homePath
        return pathCopy.withUTF8 { pBuf -> PrivacyFolder?? in
            guard isASCII(pBuf) else { return nil }
            return homeCopy.withUTF8 { hBuf -> PrivacyFolder?? in
                guard isSimpleAbsoluteHomePath(hBuf) else { return nil }
                var hLen = hBuf.count
                while hLen > 0, hBuf[hLen - 1] == 0x2F { hLen -= 1 }
                // Check if `path` sits inside `homePath/` (ASCII case-insensitive).
                var insideHome = false
                if pBuf.count > hLen, pBuf[hLen] == 0x2F {
                    var ok = true
                    for i in 0..<hLen {
                        if lowerASCII(pBuf[i]) != lowerASCII(hBuf[i]) { ok = false; break }
                    }
                    insideHome = ok
                }
                let relOffset = hLen + 1
                for entry in compiledEntries {
                    if entry.isInHome {
                        if insideHome, matchesASCII(pBuf, offset: relOffset, lowerNeedle: entry.lowerBytes) {
                            return .some(entry.kind)
                        }
                    } else {
                        if matchesASCII(pBuf, offset: 0, lowerNeedle: entry.lowerBytes) {
                            return .some(entry.kind)
                        }
                    }
                }
                return .some(nil)
            }
        }
    }

    /// The kind of protected folder `path` (absolute, standardized) sits in, if any, by its
    /// spelling only. The Mac's disk ignores case.
    /// - Parameters:
    ///   - path: An absolute, standardized path.
    ///   - homePath: The home folder the protected folders are in, as an absolute path.
    /// - Returns: The kind, or nil when `path` is in none.
    public static func containing(_ path: String, homePath: String) -> PrivacyFolder? {
        if let fast = matchASCII(path: path, homePath: homePath) { return fast }
        return of(path: path, home: URL(fileURLWithPath: homePath, isDirectory: true))
    }

    /// The kind `path` (absolute, standardized) sits in, if any. The Mac's
    /// disk ignores case, so `~/desktop/x` is on the Desktop too.
    static func of(path: String, home: URL) -> PrivacyFolder? {
        if let fast = matchASCII(path: path, homePath: home.path) { return fast }
        let lowered = path.lowercased()
        for entry in compiledEntries {
            let root = (entry.isInHome ? home.appending(path: entry.originalPath).path : entry.originalPath).lowercased()
            if lowered == root || lowered.hasPrefix(root + "/") { return entry.kind }
        }
        return nil
    }
}
