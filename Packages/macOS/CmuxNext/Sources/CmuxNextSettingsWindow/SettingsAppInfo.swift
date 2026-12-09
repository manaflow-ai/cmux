import AppKit
import CmuxNextCompat
public import CmuxNextSettings

/// `cmux.settings.apps.info`: each app entry's name and icon, from Launch Services, for Settings > Computer Use >
/// Denied Apps. The list showed raw entries like `com.apple.keychainaccess`, and the page had no name for an app
/// that was not running (Settings audit, Leo 2026-12-08, "ok agreed": "Show app names and icons, not raw bundle
/// IDs; keep the IDs as a hover"). An entry is what `computerUse.deniedApps` holds: an app id, an id prefix ending
/// in `.*` (named for the app with that id, if one is installed) or `name:<App Name>` (that name, no icon). An app
/// that is not installed answers only its `id`, and the page shows the entry as written.
@MainActor
public enum SettingsAppInfo {
    /// At most this many entries are answered per call; the denied list is a handful.
    public static let limit = 64
    /// The icon's side in points, drawn at 2x.
    private static let iconSide: CGFloat = 32

    public static func answer(_ params: CmuxNextSettings.JSONValue) async -> CmuxNextSettings.JSONValue {
        let entries = (params["ids"]?.arrayValue ?? []).compactMap(\.stringValue).prefix(limit)
        var apps: [CmuxNextSettings.JSONValue] = []
        for entry in entries { apps.append(await info(entry)) }
        return ["apps": .array(apps)]
    }

    private static func info(_ entry: String) async -> CmuxNextSettings.JSONValue {
        var fields: [String: CmuxNextSettings.JSONValue] = ["id": .string(entry)]
        if entry.hasPrefix("name:") {
            fields["name"] = .string(String(entry.dropFirst("name:".count)))
            return .object(fields)
        }
        let bundleID = entry.hasSuffix(".*") ? String(entry.dropLast(2)) : entry
        guard !bundleID.isEmpty, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            return .object(fields)
        }
        let name = FileManager.default.displayName(atPath: url.path)
        fields["name"] = .string(name.hasSuffix(".app") ? String(name.dropLast(4)) : name)
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        var rect = NSRect(x: 0, y: 0, width: iconSide * 2, height: iconSide * 2)
        // The PNG is encoded off the main actor (OffMainPNG.swift).
        if let image = icon.cgImage(forProposedRect: &rect, context: nil, hints: nil),
           let dataURL = await image.pngDataURLOffMain() {
            fields["icon"] = .string(dataURL)
        }
        return .object(fields)
    }
}
