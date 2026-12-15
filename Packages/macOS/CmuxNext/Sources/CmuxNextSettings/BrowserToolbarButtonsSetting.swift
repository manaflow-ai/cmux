/// The buttons the browser toolbar shows next to the address bar, in cmux.json (cx-d0d.81):
///
/// ```jsonc
/// "browser": { "toolbarButtons": ["media", "favorites", "downloads", "profile", "devTools"] }
/// ```
///
/// A listed button always shows (Settings > Browser > Toolbar Buttons, one switch each; Leo
/// 2026-12-07, "these buttons dont seem to work"). By default the toolbar keeps only what a page
/// needs: Back, Forward, Reload, the address bar, the Extensions button (Chromium tabs), the tab's
/// browser profile (cmuxterm-hq RFD 0050) and More. Unlisted, the media hub and Downloads still
/// show while they have something to show (media playing, a download), and the zoom level, which
/// is no switch, shows while the page is zoomed. Every other action (Favorites, DevTools, the page
/// theme) is in the More menu, whose Show in Toolbar items pin it back. A bad or unknown item is
/// dropped with a diagnostic; an id the list no longer offers (``retiredValues``) quietly. The app
/// reads the effective root (``current(_:)``), so the snapshot type does not grow.
///
/// The path, the default list (`fallback`) and every button the list may name (`values`, in
/// toolbar order) come from schemas/settings/source/browser.json (SettingsSchema+Browser.generated.swift).
public nonisolated struct BrowserToolbarButtonsSetting: Sendable, Hashable {
    /// The pinned buttons' ids.
    public var pinned: [String]

    /// Ids the list named before and no longer offers, dropped quietly (Leo 2026-12-07: "it's also
    /// a bit weird to have some of those options actually"): zoom shows by itself while the page is
    /// zoomed, design mode is the omnibar's pointer, the page theme is a More menu row.
    public static let retiredValues: Set<String> = ["zoom", "designMode", "theme"]

    public init(pinned: [String]) {
        self.pinned = pinned
    }

    /// The list in cmux.json's root; a missing list is the default.
    public static func read(_ root: JSONValue) -> BrowserToolbarButtonsSetting {
        var diagnostics: [SettingsDiagnostic] = []
        return parse(root, diagnostics: &diagnostics)
    }

    static func parse(_ root: JSONValue, diagnostics: inout [SettingsDiagnostic]) -> BrowserToolbarButtonsSetting {
        guard let value = root.value(at: configPath) else { return BrowserToolbarButtonsSetting(pinned: fallback) }
        let id = configPath.joined(separator: ".")
        guard case .array(let items) = value else {
            diagnostics.append(SettingsDiagnostic(kind: .invalidValue, path: id, message: "expected an array of button ids"))
            return BrowserToolbarButtonsSetting(pinned: fallback)
        }
        let named = items.compactMap(\.stringValue)
        let ids = named.filter(values.contains)
        // An id the list no longer offers (`retiredValues`) is dropped with no diagnostic: a list
        // written before is not wrong.
        if ids.count + named.filter(retiredValues.contains).count != items.count {
            let known = values.map { "\"\($0)\"" }.joined(separator: ", ")
            diagnostics.append(SettingsDiagnostic(kind: .invalidValue, path: id, message: "expected button ids: \(known)"))
        }
        return BrowserToolbarButtonsSetting(pinned: values.filter(ids.contains))
    }

    /// The list with `id` pinned or unpinned, in toolbar order.
    public func toggling(_ id: String) -> BrowserToolbarButtonsSetting {
        let next = pinned.contains(id) ? pinned.filter { $0 != id } : pinned + [id]
        return BrowserToolbarButtonsSetting(pinned: Self.values.filter(next.contains))
    }

    /// The value to write: nil (remove the key) when it is the default.
    public var configValue: JSONValue? {
        pinned == Self.fallback ? nil : .array(pinned.map(JSONValue.string))
    }
}

extension BrowserToolbarButtonsSetting {
    /// The pinned buttons the app applies: the effective root, so a managed value decides.
    @MainActor public static func current(_ settings: SettingsController) -> BrowserToolbarButtonsSetting {
        read(settings.snapshot.root)
    }
}
