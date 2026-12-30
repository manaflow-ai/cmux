public import CmuxNextDaemon
public import Foundation

/// `fs.write {path, text, mode: "replace", expected}`: replaces the file atomically only while its
/// revision is still `expected` (else `fs.revision_mismatch`).
public nonisolated struct FileSystemReplaceRequest: DaemonRequest {
    public static let command = "fs.write"
    public static let requiredCapability: String? = "fs-v1"

    public let path: String
    public let text: String
    public let mode = "replace"
    public let expected: String

    public init(path: String, text: String, expected: String) {
        self.path = path
        self.text = text
        self.expected = expected
    }

    public nonisolated struct Response: Decodable, Sendable, Equatable {
        public let entry: Entry

        public nonisolated struct Entry: Decodable, Sendable, Equatable {
            public let revision: String?
        }
    }
}

/// `fs.write {path, text, mode: "replace", expected, no_follow: true}` (`fs-write-nofollow-v1`): a
/// ``FileSystemReplaceRequest`` that writes through no symlink (`fs.symlink_in_path` instead).
public nonisolated struct FileSystemReplaceNoFollowRequest: DaemonRequest {
    public static let command = "fs.write"
    public static let requiredCapability: String? = "fs-write-nofollow-v1"

    public let path: String
    public let text: String
    public let mode = "replace"
    public let expected: String
    public let noFollow = true

    public init(path: String, text: String, expected: String) {
        self.path = path
        self.text = text
        self.expected = expected
    }

    public typealias Response = FileSystemReplaceRequest.Response
}
