public import CmuxNextDaemon
public import Foundation

/// `fs.watch {path}` (`fs-watch-v1`): subscribes this daemon connection to change events
/// for `path` (`fs-changed` / `fs-watch-ended`), replacing 2s `fs.stat` polling when the
/// remote daemon advertises `fs-watch-v1`.
public nonisolated struct FileSystemWatchRequest: DaemonRequest {
    public static let command = "fs.watch"
    public static let requiredCapability: String? = "fs-watch-v1"

    public let path: String

    public init(path: String) {
        self.path = path
    }

    public nonisolated struct Response: Decodable, Sendable, Equatable {
        public let watchID: String
        public let revision: String?

        enum CodingKeys: String, CodingKey {
            case watchID = "watch_id"
            case revision
        }

        public init(watchID: String, revision: String? = nil) {
            self.watchID = watchID
            self.revision = revision
        }
    }
}

/// `fs.unwatch {watch_id}` (`fs-watch-v1`): cancels a file watch opened by ``FileSystemWatchRequest``.
public nonisolated struct FileSystemUnwatchRequest: DaemonRequest {
    public static let command = "fs.unwatch"
    public static let requiredCapability: String? = "fs-watch-v1"

    public let watchID: String

    enum CodingKeys: String, CodingKey {
        case watchID = "watch_id"
    }

    public init(watchID: String) {
        self.watchID = watchID
    }

    public typealias Response = EmptyResponse
}

/// One push event delivered over a daemon subscribe stream for an active `fs.watch` lease
/// (`fs-changed` or `fs-watch-ended`).
public nonisolated struct FileSystemWatchEvent: Sendable, Hashable {
    public nonisolated enum Kind: String, Sendable, Hashable {
        case changed
        case deleted
        case renamed
        case resync
        case ended
    }

    public let watchID: String?
    public let path: String?
    public let kind: Kind
    public let revision: String?
    public let reason: String?

    public init(watchID: String? = nil, path: String? = nil, kind: Kind, revision: String? = nil, reason: String? = nil) {
        self.watchID = watchID
        self.path = path
        self.kind = kind
        self.revision = revision
        self.reason = reason
    }

    /// Decodes `fs-changed` and `fs-watch-ended` from a raw ``DaemonEvent/unknown(name:payload:)``.
    public static func decode(from event: DaemonEvent) -> FileSystemWatchEvent? {
        guard case .unknown(let name, let payload) = event else { return nil }
        let watchID = payload["watch_id"]?.stringValue
        let path = payload["path"]?.stringValue
        let revision = payload["revision"]?.stringValue
        switch name {
        case "fs-changed":
            let kind: Kind = switch payload["kind"]?.stringValue {
            case "deleted"?, "removed"?: .deleted
            case "renamed"?: .renamed
            case "resync"?, "overflow"?: .resync
            default: .changed
            }
            return FileSystemWatchEvent(watchID: watchID, path: path, kind: kind, revision: revision)
        case "fs-watch-ended":
            return FileSystemWatchEvent(watchID: watchID, path: path, kind: .ended, reason: payload["reason"]?.stringValue)
        default:
            return nil
        }
    }
}
