import Foundation

/// One browser profile in the Rooms & Profiles section.
public struct SettingsBrowserProfileRow: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    /// One of the 9 color names, or nil.
    public let color: String?
    /// An SF Symbol name or one emoji, or nil.
    public let icon: String?
    /// The built-in profile (`default`), which cannot be deleted; not necessarily the one new tabs use.
    public let isDefault: Bool
    /// New tabs open in it: the browser's own cascade (space default, else `default`) resolves to it.
    public let isNewTabDefault: Bool
    /// Where an imported profile came from ("Google Chrome · Work"), or nil.
    public let source: String?

    public init(id: String, name: String, color: String? = nil, icon: String? = nil, isDefault: Bool = false, isNewTabDefault: Bool = false,
                source: String? = nil) {
        self.id = id
        self.name = name
        self.color = color
        self.icon = icon
        self.isDefault = isDefault
        self.isNewTabDefault = isNewTabDefault
        self.source = source
    }
}
