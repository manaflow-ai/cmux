package import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Finds the pull request an agent session opened. Claude Code writes a
/// `{"type":"pr-link","prUrl":…}` line into the session's transcript
/// (`<projects>/<folder>/<session id>.jsonl`) when it creates or links a pull
/// request; the newest such line wins. Other agents record none yet.
package nonisolated struct VaultPullRequests: Sendable {
    /// The Claude Code `projects` folders searched, in order.
    package let claudeProjects: [URL]
    /// How much of a transcript's end is read (pr-link lines sit near the end).
    package let tailBytes: Int

    /// - Parameter claudeProjects: Defaults to `$CLAUDE_CONFIG_DIR/projects` and `~/.claude/projects`.
    package init(claudeProjects: [URL]? = nil, tailBytes: Int = 1 << 20,
         environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.claudeProjects = claudeProjects ?? Self.defaultProjects(environment: environment)
        self.tailBytes = tailBytes
    }

    package static func defaultProjects(environment: [String: String]) -> [URL] {
        var roots: [URL] = []
        if let config = environment["CLAUDE_CONFIG_DIR"], !config.isEmpty {
            roots.append(URL(fileURLWithPath: (config as NSString).expandingTildeInPath).appendingPathComponent("projects"))
        }
        roots.append(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects"))
        return roots
    }

    /// The session's pull request URL, read off the main actor; nil when none is recorded.
    package func url(provider: String, sessionID: String) async -> URL? {
        let finder = self
        return await Task.detached(priority: .userInitiated) { finder.find(provider: provider, sessionID: sessionID) }.value
    }

    package func find(provider: String, sessionID: String) -> URL? {
        guard ["claude", "claude-code", "claude_code"].contains(provider.lowercased()),
              !sessionID.isEmpty, !sessionID.contains("/"), !sessionID.hasPrefix(".") else { return nil }
        for transcript in transcripts(sessionID: sessionID) {
            if let url = lastPullRequest(in: transcript) { return url }
        }
        return nil
    }

    private func transcripts(sessionID: String) -> [URL] {
        let fm = FileManager.default
        let name = sessionID + ".jsonl"
        return claudeProjects.flatMap { root -> [URL] in
            let folders = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
            return folders.map { $0.appendingPathComponent(name) }.filter { fm.fileExists(atPath: $0.path) }
        }
    }

    private func lastPullRequest(in transcript: URL) -> URL? {
        guard let handle = try? FileHandle(forReadingFrom: transcript) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let start = size > UInt64(tailBytes) ? size - UInt64(tailBytes) : 0
        // concurrency-allow: one capped tail read; the app runs it in a detached task (`url`), off the main actor
        guard (try? handle.seek(toOffset: start)) != nil, let data = try? handle.readToEnd() else { return nil }
        return Self.lastPullRequest(in: data)
    }

    /// Backward raw-byte line scanner over a transcript tail: avoids allocating a full UTF-8 `String`
    /// and splitting all lines when the newest `pr-link` record sits near the end (or is absent).
    package static func lastPullRequest(in data: Data) -> URL? {
        guard data.count >= 7 else { return nil }
        return data.withUnsafeBytes { rawBuf -> URL? in
            guard let base = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
            var end = rawBuf.count
            while end > 0 {
                // Skip trailing/empty newlines (matches `split(separator: "\n")`).
                while end > 0 && base[end &- 1] == 0x0A { end &-= 1 }
                if end == 0 { break }
                var start = end &- 1
                while start > 0 && base[start &- 1] != 0x0A { start &-= 1 }
                let len = end &- start
                if len >= 7, containsPRLinkMarker(base + start, count: len) {
                    let lineData = Data(bytes: base + start, count: len)
                    if let url = parsePRLinkURL(lineData) {
                        return url
                    }
                }
                end = start
            }
            return nil
        }
    }

    /// Fast raw-byte search for ASCII `"pr-link"` using `memchr` on `p` (0x70).
    @inline(__always)
    private static func containsPRLinkMarker(_ ptr: UnsafePointer<UInt8>, count: Int) -> Bool {
        var offset = 0
        let limit = count &- 7
        while offset <= limit {
            guard let found = memchr(ptr + offset, 0x70, (limit &- offset) &+ 1) else {
                return false
            }
            let pos = UnsafeRawPointer(found) - UnsafeRawPointer(ptr)
            if ptr[pos &+ 1] == 0x72 && ptr[pos &+ 2] == 0x2D && ptr[pos &+ 3] == 0x6C
                && ptr[pos &+ 4] == 0x69 && ptr[pos &+ 5] == 0x6E && ptr[pos &+ 6] == 0x6B {
                return true
            }
            offset = pos &+ 1
        }
        return false
    }

    private static func parsePRLinkURL(_ lineData: Data) -> URL? {
        let parsed = (try? JSONSerialization.jsonObject(with: lineData) as? [String: Any])
            ?? (try? JSONSerialization.jsonObject(with: Data(String(decoding: lineData, as: UTF8.self).utf8)) as? [String: Any])
        guard let object = parsed,
              object["type"] as? String == "pr-link",
              let link = object["prUrl"] as? String,
              let url = URL(string: link),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return nil }
        return url
    }
}
