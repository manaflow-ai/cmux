import CmuxNextDesign
public import CmuxNextSettings
import Foundation

/// One browser profile row in Settings > Browser Profiles.
public struct SettingsBrowserProfileRow: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    /// One of the 9 color names, or nil.
    public let color: String?
    /// An SF Symbol name, one emoji, or a stored asset ref, or nil.
    public let icon: String?
    /// True when this profile is the active app-wide default for new tabs.
    public let isDefault: Bool
    /// True only for the built-in `default` profile record.
    public let isBuiltIn: Bool
    /// False for the built-in record and for whichever profile is currently default.
    public let canDelete: Bool
    /// True for internal/test profiles (Agent Browser, lab-*, e2e_*, etc.).
    public let isInternal: Bool
    /// Where an imported profile came from ("Google Chrome · Work"), or nil.
    public let source: String?

    public init(id: String, name: String, color: String? = nil, icon: String? = nil,
                isDefault: Bool = false, isBuiltIn: Bool? = nil, canDelete: Bool? = nil,
                isInternal: Bool = false, source: String? = nil) {
        self.id = id
        self.name = name
        self.color = color
        self.icon = icon
        self.isDefault = isDefault
        let builtIn = isBuiltIn ?? (id == "default")
        self.isBuiltIn = builtIn
        self.canDelete = canDelete ?? (!builtIn && !isDefault)
        self.isInternal = isInternal
        self.source = source
    }

    public var hostJSON: JSONValue {
        .object([
            "id": .string(id),
            "name": .string(name),
            "color": color.map(JSONValue.string) ?? .null,
            "icon": icon.map(JSONValue.string) ?? .null,
            "is_default": .bool(isDefault),
            "is_built_in": .bool(isBuiltIn),
            "can_delete": .bool(canDelete),
            "is_internal": .bool(isInternal),
            "source": source.map(JSONValue.string) ?? .null,
        ])
    }

    /// Host-lists payload for the `browser_profiles` section (`browser_profiles` + `profile_colors`).
    @MainActor
    public static func hostSectionJSON(rows: [SettingsBrowserProfileRow]) -> [String: JSONValue] {
        [
            "browser_profiles": .array(rows.map(\.hostJSON)),
            "profile_colors": .array(GroupColor.allCases.map { color in
                ["name": .string(color.rawValue), "swatch": .string(SettingsListRow.hex(color.markColor)), "fill": .string(SettingsListRow.hex(color.chipFill))]
            }),
        ]
    }
}
