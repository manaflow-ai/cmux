import Foundation

/// Parsed live session record written by Perplexity CLI to
/// `<stateRoot>/runtime/<bucket>/sessions/<pid>.json`.
public struct PerplexitySessionRecord: Equatable, Sendable {
    public let sessionId: String
    public let cwd: String
    public let pane: String?
    public let title: String?
    public let updatedAt: Int64

    public init(
        sessionId: String,
        cwd: String,
        pane: String? = nil,
        title: String? = nil,
        updatedAt: Int64 = 0
    ) {
        self.sessionId = sessionId
        self.cwd = cwd
        self.pane = pane
        self.title = title
        self.updatedAt = updatedAt
    }
}

/// Resolves Perplexity CLI live session metadata for a running interactive process.
///
/// Perplexity CLI writes `<stateRoot>/runtime/<bucket>/sessions/<pid>.json` while an
/// interactive session runs, recording `sessionId`, `cwd`, optional `pane`
/// (`cmux:<surface_id>`), `title`, and `updatedAt`. This type reads and validates
/// that file without spawning processes or calling the network.
public struct PerplexitySessionResolver: Sendable {
    /// Maximum session JSON size accepted before failing closed.
    static let maxSessionFileBytes = 64 * 1024

    private struct RawSessionEntry: Decodable {
        let sessionId: String?
        let cwd: String?
        let pane: String?
        let title: String?
        let updatedAt: Int64?
    }

    public init() {}

    /// Returns the Perplexity CLI client state directory (`~/.perplexity/computer`,
    /// falling back to legacy `~/.perplexity/code` when `computer/` does not exist).
    public static func stateRoot(
        homeDirectory: String = NSHomeDirectory(),
        fileManager: FileManager = .default
    ) -> URL {
        let profileDir = URL(fileURLWithPath: homeDirectory, isDirectory: true)
            .appendingPathComponent(".perplexity", isDirectory: true)
        let current = profileDir.appendingPathComponent("computer", isDirectory: true)
        let legacy = profileDir.appendingPathComponent("code", isDirectory: true)
        var isDir: ObjCBool = false
        if !fileManager.fileExists(atPath: current.path, isDirectory: &isDir),
           fileManager.fileExists(atPath: legacy.path, isDirectory: &isDir),
           isDir.boolValue {
            return legacy
        }
        return current
    }

    /// Returns true when `arguments` describe an interactive Perplexity Computer session
    /// rather than `exec`, `--json`, `--non-interactive`, `--daemon`, or a subcommand.
    public static func isInteractiveInvocation(arguments: [String]) -> Bool {
        guard !arguments.isEmpty else { return false }
        return AgentLaunchSanitizer.preservedArguments(
            kind: "perplexity",
            args: Array(arguments.dropFirst())
        ) != nil
    }

    /// Rewrites a versioned Perplexity CLI install path (`.../cli/versions/<ver>/perplexity`)
    /// to its sibling stable symlink (`.../cli/current/perplexity`) when that file exists
    /// and is executable, so CLI auto-updates do not break restored sessions.
    public static func stableExecutablePath(
        for executablePath: String,
        fileManager: FileManager = .default
    ) -> String {
        let url = URL(fileURLWithPath: executablePath)
        guard url.lastPathComponent == "perplexity" else { return executablePath }
        let versionDir = url.deletingLastPathComponent()
        let versionsDir = versionDir.deletingLastPathComponent()
        guard versionsDir.lastPathComponent == "versions" else { return executablePath }
        let currentBinary = versionsDir
            .deletingLastPathComponent()
            .appendingPathComponent("current", isDirectory: true)
            .appendingPathComponent("perplexity", isDirectory: false)
        guard fileManager.isExecutableFile(atPath: currentBinary.path) else {
            return executablePath
        }
        return currentBinary.path
    }

    /// Reads and validates the live session record for `pid`.
    ///
    /// - Parameters:
    ///   - pid: Live PID of the `perplexity` process.
    ///   - expectedSurfaceID: Surface UUID owning the process; rejects records whose
    ///     `pane` explicitly names a different `cmux:` surface.
    ///   - homeDirectory: Home directory override for tests.
    ///   - fileManager: File manager override for tests.
    public func resolve(
        pid: Int,
        expectedSurfaceID: UUID? = nil,
        homeDirectory: String = NSHomeDirectory(),
        fileManager: FileManager = .default
    ) -> PerplexitySessionRecord? {
        guard pid > 0 else { return nil }
        let runtimeDir = Self.stateRoot(
            homeDirectory: homeDirectory,
            fileManager: fileManager
        ).appendingPathComponent("runtime", isDirectory: true)

        var candidateFiles: [URL] = []
        if let runtimeSubdirs = try? fileManager.contentsOfDirectory(
            at: runtimeDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            for dir in runtimeSubdirs {
                guard (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
                    continue
                }
                let file = dir
                    .appendingPathComponent("sessions", isDirectory: true)
                    .appendingPathComponent("\(pid).json", isDirectory: false)
                if fileManager.fileExists(atPath: file.path) {
                    candidateFiles.append(file)
                }
            }
        }

        var bestRecord: PerplexitySessionRecord?
        var bestMatchesPane = false
        for file in candidateFiles {
            guard let record = decodeAndValidate(
                file: file,
                expectedSurfaceID: expectedSurfaceID,
                fileManager: fileManager
            ) else {
                continue
            }
            let matchesPane = Self.paneMatchesExpectedSurface(record.pane, expectedSurfaceID: expectedSurfaceID)
            if bestRecord == nil
                || (matchesPane && !bestMatchesPane)
                || (matchesPane == bestMatchesPane && record.updatedAt > (bestRecord?.updatedAt ?? .min)) {
                bestRecord = record
                bestMatchesPane = matchesPane
            }
        }
        return bestRecord
    }

    private func decodeAndValidate(
        file: URL,
        expectedSurfaceID: UUID?,
        fileManager: FileManager
    ) -> PerplexitySessionRecord? {
        guard let attributes = try? fileManager.attributesOfItem(atPath: file.path),
              let fileType = attributes[.type] as? FileAttributeType,
              fileType == .typeRegular,
              let size = (attributes[.size] as? NSNumber)?.intValue,
              size > 0,
              size <= Self.maxSessionFileBytes,
              let data = try? Data(contentsOf: file),
              let raw = try? JSONDecoder().decode(RawSessionEntry.self, from: data),
              let sessionId = Self.safeToken(raw.sessionId),
              let cwd = Self.absoluteNonEmpty(raw.cwd) else {
            return nil
        }

        let pane = raw.pane.flatMap { Self.normalizedNonEmpty($0) }
        if let pane,
           let expectedSurfaceID,
           pane.hasPrefix("cmux:"),
           !Self.paneMatchesExpectedSurface(pane, expectedSurfaceID: expectedSurfaceID) {
            return nil
        }

        let title = raw.title.flatMap { Self.normalizedNonEmpty($0) }
        return PerplexitySessionRecord(
            sessionId: sessionId,
            cwd: cwd,
            pane: pane,
            title: title,
            updatedAt: raw.updatedAt ?? 0
        )
    }

    private static func paneMatchesExpectedSurface(_ pane: String?, expectedSurfaceID: UUID?) -> Bool {
        guard let pane,
              let expectedSurfaceID,
              pane.hasPrefix("cmux:") else {
            return false
        }
        guard let lastSegment = pane.split(separator: ":").last else {
            return false
        }
        return lastSegment.caseInsensitiveCompare(expectedSurfaceID.uuidString) == .orderedSame
    }

    private static func absoluteNonEmpty(_ value: String?) -> String? {
        guard let trimmed = normalizedNonEmpty(value),
              trimmed.hasPrefix("/"),
              !containsControlCharacters(trimmed) else {
            return nil
        }
        return trimmed
    }

    private static func safeToken(_ value: String?) -> String? {
        guard let trimmed = normalizedNonEmpty(value),
              !trimmed.hasPrefix("-"),
              !containsControlCharacters(trimmed),
              !trimmed.contains(where: { $0.isWhitespace }) else {
            return nil
        }
        return trimmed
    }

    private static func normalizedNonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func containsControlCharacters(_ value: String) -> Bool {
        value.unicodeScalars.contains { scalar in
            scalar.value < 0x20 || scalar.value == 0x7f
        }
    }
}
