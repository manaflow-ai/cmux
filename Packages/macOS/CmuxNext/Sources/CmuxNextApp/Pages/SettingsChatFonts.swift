import CmuxNextAgentPane
import CmuxNextCompat
import CmuxNextPages
import Foundation

/// Serves Settings Interface Font preview faces (`cmux-page://cmux.settings/chat-font/<Name>.woff2`)
/// directly from `CmuxNextAgentPane`'s bundled `agent-pane/chunks/` so `CmuxNextPages` does not
/// ship a duplicate ~388 KiB copy of all 11 bundled `.woff2` files.
struct SettingsChatFonts: Sendable {
    static let prefix = "chat-font"
    private static let woff2Suffix = ".woff2"
    private static let dataURLPrefix = Data("data:font/woff2;base64,".utf8)
    private static let woff2Magic: [UInt8] = [0x77, 0x4F, 0x46, 0x32]  // "wOF2"
    private static let maxStemLength = 96

    private let chunksDirectory: @Sendable () async -> URL?

    init(chunksDirectory: @escaping @Sendable () async -> URL? = SettingsChatFonts.defaultChunksDirectory) {
        self.chunksDirectory = chunksDirectory
    }

    /// Resolves `name` (e.g. `Inter-latin-wght.woff2`) from the active agent-pane chunks directory
    /// off the main actor. Returns nil on invalid names, missing chunks, or non-WOFF2 payloads.
    func woff2(named name: String) async -> Data? {
        guard let stem = Self.validatedStem(for: name),
              let dir = await chunksDirectory() else { return nil }
        return await Self.readFontData(stem: stem, in: dir)
    }

    static func defaultChunksDirectory() async -> URL? {
        guard let bundledRoot = await MainActor.run(body: { AgentPaneView.bundledPage?.deletingLastPathComponent() }) else {
            return nil
        }
        let activeRoot = await WebBundleOverlay.shared.root(for: bundledRoot)
        return activeRoot.appendingPathComponent("chunks", isDirectory: true)
    }

    nonisolated static func validatedStem(for name: String) -> String? {
        guard name.hasSuffix(woff2Suffix) else { return nil }
        let stem = String(name.dropLast(woff2Suffix.count))
        guard !stem.isEmpty, stem.count <= maxStemLength,
              stem.utf8.allSatisfy({ byte in
                  (byte >= 0x41 && byte <= 0x5A)     // A-Z
                      || (byte >= 0x61 && byte <= 0x7A)  // a-z
                      || (byte >= 0x30 && byte <= 0x39)  // 0-9
                      || byte == 0x2D || byte == 0x5F    // - _
              }) else { return nil }
        return stem
    }

    nonisolated static func matchesChunk(filename: String, stem: String) -> Bool {
        let prefix = stem + "-"
        guard filename.hasPrefix(prefix) else { return false }
        var tail = filename.dropFirst(prefix.count)
        if tail.hasSuffix(".js" + PagePackedFile.suffix) {
            tail = tail.dropLast((".js" + PagePackedFile.suffix).count)
        } else if tail.hasSuffix(".js") {
            tail = tail.dropLast(".js".count)
        } else {
            return false
        }
        // esbuild content hashes are short alphanumeric tokens; disallowing "-" prevents a shorter
        // stem from matching a longer hyphenated font name.
        return !tail.isEmpty && tail.utf8.allSatisfy { byte in
            (byte >= 0x41 && byte <= 0x5A)
                || (byte >= 0x61 && byte <= 0x7A)
                || (byte >= 0x30 && byte <= 0x39)
        }
    }

    nonisolated static func extractWoff2(from chunk: Data) -> Data? {
        guard let marker = chunk.range(of: dataURLPrefix) else { return nil }
        let start = marker.upperBound
        guard let end = chunk[start...].firstIndex(where: { $0 == 0x22 || $0 == 0x27 }) else { return nil }
        guard end > start,
              let decoded = Data(base64Encoded: Data(chunk[start..<end])),
              decoded.starts(with: woff2Magic) else { return nil }
        return decoded
    }

    @concurrent nonisolated static func readFontData(stem: String, in directory: URL) async -> Data? {
        // concurrency-allow: @concurrent, so directory scan, disk read, inflate, and base64 decode run off the main actor
        let base = directory.standardizedFileURL.resolvingSymlinksInPath()
        guard let entries = try? FileManager.checked.contentsOfDirectory(
            at: base, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return nil }
        let matches = entries
            .filter { matchesChunk(filename: $0.lastPathComponent, stem: stem) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        for entry in matches {
            let resolved = entry.standardizedFileURL.resolvingSymlinksInPath()
            guard resolved.deletingLastPathComponent().path == base.path else { continue }
            let raw: Data?
            if resolved.lastPathComponent.hasSuffix(PagePackedFile.suffix) {
                let logical = URL(fileURLWithPath: String(resolved.path.dropLast(PagePackedFile.suffix.count)))
                raw = PagePackedFile.read(logical)
            } else {
                raw = try? Data(blockingContentsOf: resolved, options: .mappedIfSafe)
            }
            if let raw, let woff2 = extractWoff2(from: raw) {
                return woff2
            }
        }
        return nil
    }
}
