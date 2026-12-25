import Foundation

extension RemoteLayerMessage {
    /// Helper to cmux: open `url` as a link clicked in cmux opens, by the person's link settings (a cmux browser tab
    /// beside the helper's pane, or the default browser). cmux opens only `http` and `https` links this way and skips
    /// any other scheme. `background`: open the tab without selecting it, as a Command-click does.
    public struct OpenLink: Codable, Equatable, Sendable {
        public var url: String
        public var background: Bool?
        public init(url: String, background: Bool? = nil) {
            self.url = url
            self.background = background
        }

        /// The link to open, nil unless it is an `http` or `https` URL with a host.
        public var webURL: URL? {
            guard let url = URL(string: url), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
                  url.host?.isEmpty == false else { return nil }
            return url
        }
    }
}
