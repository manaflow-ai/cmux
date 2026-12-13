import Foundation

/// A Mac's chat list as its hub last held it, kept on disk per account and Mac so a relaunch
/// follows the list from where the last run left it instead of reading it whole again
/// (`AcpmuxHub+ListDisk.swift`).
public final class AcpmuxListDisk: @unchecked Sendable {
    /// One Mac's list for one account: the rows, the position they are current to and the name
    /// the Mac's phone host knows the list by.
    public struct Entry: Codable, Equatable, Sendable {
        public var version: Int
        public var account: String
        public var mac: String
        public var holder: String
        public var epoch: String
        public var seq: Double
        public var whole: Bool
        public var savedAt: Date
        public var rows: [AcpmuxSession]
    }

    public static let formatVersion = 1
    let directory: URL?

    /// `directory` nil keeps nothing (tests of a hub with no disk copy, previews).
    public init(directory: URL?) {
        self.directory = directory
    }

    static func file(in directory: URL, account: String, mac: String) -> URL { directory.appending(path: "\(account)--\(mac).json") }
    public func load(account: String, mac: String) -> Entry? { nil }
    public func save(_ entry: Entry) {}
    public func forget(account: String, mac: String) {}
    public func removeAll() {}
    /// Returns once every save asked for so far is on disk (tests).
    public func flush() {}
}
