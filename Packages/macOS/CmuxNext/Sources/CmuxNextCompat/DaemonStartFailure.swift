#if canImport(Darwin)
import Darwin
#endif
public import Foundation

/// Why the launcher's last `server ensure` failed: what the person reads beside "Restart cmux-tui"
/// while no daemon runs (restore fuzz h2). A full disk is told apart, because only freeing space
/// fixes it and the app then starts the daemon again by itself.
public nonisolated struct DaemonStartFailure: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        /// The volume under the daemon's state has no space left, or the start said so.
        case diskFull = "disk_full"
        /// Any other failure.
        case failed
    }

    public let kind: Kind
    /// The failure as the launcher saw it, for Copy Details and `debug.daemon`.
    public let detail: String

    public init(kind: Kind, detail: String) {
        self.kind = kind
        self.detail = detail
    }

    public var isDiskFull: Bool { kind == .diskFull }

    /// Less free space than this on the state's volume reads as a full disk.
    package static let lowSpaceBytes: UInt64 = 64 << 20

    /// The words a failure caused by a full disk carries (ENOSPC, SQLite's SQLITE_FULL).
    private static let diskFullMarkers = ["no space left on device", "os error 28", "enospc", "disk is full", "disk full"]

    /// Whether `text` (an error's words) says the disk is full.
    package static func saysDiskFull(_ text: String) -> Bool {
        let lowered = text.lowercased()
        return diskFullMarkers.contains { lowered.contains($0) }
    }

    /// `error`'s failure; `freeBytes` is the free space on the state's volume (nil: unknown).
    package init(_ error: any Error, freeBytes: UInt64?) {
        let detail = String(describing: error)
        let lowSpace = freeBytes.map { $0 < Self.lowSpaceBytes } ?? false
        self.init(kind: Self.saysDiskFull(detail) || lowSpace ? .diskFull : .failed, detail: detail)
    }

    /// Free bytes on the volume that holds `url`, or on its nearest existing parent; nil when
    /// none can be read. One `statfs` per folder: only after a failed ensure, off the main actor.
    package static func freeBytes(at url: URL) -> UInt64? {
        #if canImport(Darwin)
        var path = url.path
        for _ in 0..<64 {
            var info = statfs()
            if statfs(path, &info) == 0 {
                let (bytes, overflow) = info.f_bavail.multipliedReportingOverflow(by: UInt64(truncatingIfNeeded: info.f_bsize))
                return overflow ? .max : bytes
            }
            let parent = (path as NSString).deletingLastPathComponent
            guard !parent.isEmpty, parent != path else { return nil }
            path = parent
        }
        return nil
        #else
        return nil
        #endif
    }
}

/// The session owner is still restoring: one progress line of `server ensure --restore-progress`.
public nonisolated struct RestoreProgressReport: Sendable, Equatable {
    public var session: String
    /// The owner's pid; nil when the ensure does not know it yet.
    public var pid: Int32?
    /// How long the ensure has waited on the restore.
    public var waitedMs: UInt64
    /// When the line arrived.
    public var updatedAt: Date

    public init(session: String, pid: Int32?, waitedMs: UInt64, updatedAt: Date) {
        self.session = session
        self.pid = pid
        self.waitedMs = waitedMs
        self.updatedAt = updatedAt
    }

    private struct Line: Decodable {
        var progress: String
        var session: String
        var pid: UInt64?
        var waitedMs: UInt64
        enum CodingKeys: String, CodingKey { case progress, session, pid, waitedMs = "waited_ms" }
    }

    /// The report a stdout line carries; nil for any other line (the ensure's reply).
    package static func parse(_ line: String, at now: Date = Date()) -> RestoreProgressReport? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("{"), trimmed.contains("\"progress\""),
              let decoded = try? JSONCoders.decode(Line.self, from: Data(trimmed.utf8)),
              decoded.progress == "restoring" else { return nil }
        return RestoreProgressReport(session: decoded.session, pid: decoded.pid.flatMap { Int32(exactly: $0) },
                                     waitedMs: decoded.waitedMs, updatedAt: now)
    }
}

