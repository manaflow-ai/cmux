public import CmuxNextSettings
import Foundation

/// One browser profile in Settings > Browser Profiles.
public struct SettingsBrowserProfileRow: Identifiable, Hashable, Sendable {
    public struct Proxy: Hashable, Sendable {
        public let scheme: String
        public let host: String
        public let port: Int
        public let bypass: [String]

        public init(scheme: String, host: String, port: Int, bypass: [String] = []) {
            self.scheme = scheme
            self.host = host
            self.port = port
            self.bypass = bypass
        }
    }

    public let id: String
    public let name: String
    /// One of the 9 color names, or nil.
    public let color: String?
    /// An SF Symbol name, one emoji, or an asset ref, or nil.
    public let icon: String?
    public let isDefault: Bool
    /// Where an imported profile came from ("Google Chrome · Work"), or nil.
    public let source: String?
    /// Number of currently open browser tabs using this profile.
    public let openTabs: Int
    /// Optional proxy configuration for this profile, nil when direct.
    public let proxy: Proxy?

    public init(id: String, name: String, color: String? = nil, icon: String? = nil, isDefault: Bool = false,
                source: String? = nil, openTabs: Int = 0, proxy: Proxy? = nil) {
        self.id = id
        self.name = name
        self.color = color
        self.icon = icon
        self.isDefault = isDefault
        self.source = source
        self.openTabs = openTabs
        self.proxy = proxy
    }

    /// JSON representation for `cmux.settings.host.lists` (`browser_profiles`).
    public var hostJSON: JSONValue {
        let proxyJSON: JSONValue = proxy.map { proxy in
            .object([
                "scheme": .string(proxy.scheme),
                "host": .string(proxy.host),
                "port": .number(Double(proxy.port)),
                "bypass": .array(proxy.bypass.map(JSONValue.string)),
            ])
        } ?? .null
        return .object([
            "id": .string(id),
            "name": .string(name),
            "color": color.map(JSONValue.string) ?? .null,
            "icon": icon.map(JSONValue.string) ?? .null,
            "is_default": .bool(isDefault),
            "source": source.map(JSONValue.string) ?? .null,
            "open_tabs": .number(Double(openTabs)),
            "proxy": proxyJSON,
        ])
    }
}
