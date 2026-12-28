import CmuxNextCompat
public import Foundation
import WebKit

/// Decodes bundled chat UI `.woff2` faces (`<Stem>.woff2`) out of `CmuxNextAgentPane`'s
/// `agent-pane/chunks/<Stem>-<hash>.js(.deflate)` outputs so `CmuxNextPages` does not ship a
/// duplicate copy of the 11 bundled faces.
public nonisolated struct ChatFontChunkReader: Sendable {
    public static let prefix = "chat-font"
    public let chunksDirectory: URL

    private let woff2Suffix = ".woff2"
    private let dataURLPrefix = Data("data:font/woff2;base64,".utf8)
    private let woff2Magic: [UInt8] = [0x77, 0x4F, 0x46, 0x32]  // "wOF2"
    private let maxStemLength = 96

    public init(chunksDirectory: URL) {
        self.chunksDirectory = chunksDirectory
    }

    /// Reads and decodes `name` (e.g. `Inter-latin-wght.woff2`) from `chunksDirectory` off the
    /// main actor. Returns nil on invalid names, escaping symlinks, missing chunks, or non-WOFF2
    /// payloads.
    @concurrent public func readFont(named name: String) async -> Data? {
        // concurrency-allow: @concurrent, so directory scan, disk read, inflate, and base64 decode run off the main actor
        guard let stem = validatedStem(for: name) else { return nil }
        let base = chunksDirectory.standardizedFileURL.resolvingSymlinksInPath()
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
        for archivedName in PagePackedFile.archiveEntryNames(in: base)
        where matchesChunk(filename: archivedName, stem: stem) {
            if let raw = PagePackedFile.read(base.appendingPathComponent(archivedName)),
               let woff2 = extractWoff2(from: raw) {
                return woff2
            }
        }
        return nil
    }

    private func validatedStem(for name: String) -> String? {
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

    private func matchesChunk(filename: String, stem: String) -> Bool {
        let prefix = stem + "-"
        guard filename.hasPrefix(prefix) else { return false }
        var tail = filename.dropFirst(prefix.count)
        let packedSuffix = ".js" + PagePackedFile.suffix
        if tail.hasSuffix(packedSuffix) {
            tail = tail.dropLast(packedSuffix.count)
        } else if tail.hasSuffix(".js") {
            tail = tail.dropLast(".js".count)
        } else {
            return false
        }
        // esbuild content hashes are alphanumeric tokens; disallowing "-" prevents a shorter stem
        // from matching a longer hyphenated font name.
        return !tail.isEmpty && tail.utf8.allSatisfy { byte in
            (byte >= 0x41 && byte <= 0x5A)
                || (byte >= 0x61 && byte <= 0x7A)
                || (byte >= 0x30 && byte <= 0x39)
        }
    }

    private func extractWoff2(from chunk: Data) -> Data? {
        guard let marker = chunk.range(of: dataURLPrefix) else { return nil }
        let start = marker.upperBound
        guard let end = chunk[start...].firstIndex(where: { $0 == 0x22 || $0 == 0x27 }) else { return nil }
        guard end > start,
              let decoded = Data(base64Encoded: Data(chunk[start..<end])),
              decoded.starts(with: woff2Magic) else { return nil }
        return decoded
    }
}

/// Resolves Settings' `/chat-font/<Name>.woff2` requests against the agent-pane chunks folder of
/// the exact web update pinned to the requesting page (with a per-resolver bounded cache keyed by
/// the resolved chunks directory path so updates never mix).
@MainActor
final class ChatFontResourceResolver {
    private let maxCacheEntries = 32
    private var cache: [String: Data] = [:]
    var overlay: WebBundleOverlay
    var servedViews: WebBundleServedViews
    var bundledAgentPaneRoot: () -> URL?

    init(
        overlay: WebBundleOverlay = .shared,
        servedViews: WebBundleServedViews = .shared,
        bundledAgentPaneRoot: @escaping () -> URL? = {
            Bundle.main.resourceURL.map(PageDescriptor.agentPaneResources(inAppResources:))
        }
    ) {
        self.overlay = overlay
        self.servedViews = servedViews
        self.bundledAgentPaneRoot = bundledAgentPaneRoot
    }

    func response(for request: PageResourceRequest, page: PageDescriptor, live: WebDevOverride, webView: WKWebView?) async -> PageChromiumResponse? {
        guard request.prefix == ChatFontChunkReader.prefix,
              page.id.lowercased() == PageDescriptor.settings.id else { return nil }
        guard request.path.count == 1,
              let name = request.path[0].removingPercentEncoding,
              let bundled = bundledAgentPaneRoot() else { return .notFound }
        let update = if let webView {
            await servedViews.root(for: bundled, in: webView, overlay: overlay)
        } else {
            await overlay.root(for: bundled)
        }
        let resolved = live.overlayRoot("agent-pane") ?? update
        let chunksDir = resolved.appendingPathComponent("chunks", isDirectory: true)
        let key = chunksDir.standardizedFileURL.resolvingSymlinksInPath().path + "/" + name
        if let cached = cache[key] {
            return PageChromiumResponse(status: 200, mimeType: "font/woff2", body: cached)
        }
        guard let data = await ChatFontChunkReader(chunksDirectory: chunksDir).readFont(named: name) else {
            return .notFound
        }
        if cache[key] == nil, cache.count >= maxCacheEntries {
            cache.removeAll(keepingCapacity: true)
        }
        cache[key] = data
        return PageChromiumResponse(status: 200, mimeType: "font/woff2", body: data)
    }
}
