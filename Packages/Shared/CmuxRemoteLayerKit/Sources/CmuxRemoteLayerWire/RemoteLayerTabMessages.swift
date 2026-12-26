import Foundation

extension RemoteLayerMessage {
    /// Helper to cmux: where are the tabs behind `links` (each a ``SurfaceOpen/link`` cmux gave this helper)? cmux
    /// answers ``TabsStatus`` with the same `id`.
    public struct TabsCheck: Codable, Equatable, Sendable {
        /// The most links of one question; those past it are answered `unknown`.
        public static let limit = 1000

        public var id: UInt64
        public var links: [String]
        public init(id: UInt64, links: [String]) {
            self.id = id
            self.links = links
        }
    }

    /// cmux to helper: each link of ``TabsCheck`` `id` and where its tab is: `open`, `reopenable`, `gone` or `unknown`
    /// (PROTOCOL.md, "Tabs that last").
    public struct TabsStatus: Codable, Equatable, Sendable {
        public var id: UInt64
        public var tabs: [String: String]
        public init(id: UInt64, tabs: [String: String]) {
            self.id = id
            self.tabs = tabs
        }
    }
}
