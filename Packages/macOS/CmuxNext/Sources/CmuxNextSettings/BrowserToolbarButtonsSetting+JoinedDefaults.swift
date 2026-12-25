public import Foundation

extension BrowserToolbarButtonsSetting {
    /// The default list before any button joined it (cx-d0d.81). A button in `fallback` and not here joined the
    /// defaults later and must be in ``joinedDefaults`` (BrowserToolbarJoinedDefaultsTests checks it).
    static let firstDefaults = ["media", "zoom", "downloads"]

    /// The buttons that joined the default list after a person could store their own, oldest first. A Show in
    /// Toolbar pick writes the whole list, so a list stored before a button joined never names it, and reads as
    /// that button unpinned: the profile button that left the address bar for the toolbar (cmux#51248, 2026-11-25)
    /// never showed for anyone who had pinned DevTools before (Lawrence 2026-12-06: "bring back browser profile
    /// button"). The launch pass (``SettingsController/addJoinedBrowserToolbarDefaults(marker:)``) pins each once.
    /// Add a button here when it joins `fallback`.
    public static let joinedDefaults = ["profile"]

    /// A stored list (`stored`, as in the file) with `ids` pinned: known buttons in toolbar order, then anything
    /// unknown the file held, kept as it was (its diagnostic stays the person's to read). A retired id
    /// (``retiredValues``: zoom, design mode, the page theme, #77190) is not kept: the parser drops it quietly,
    /// so writing it back would only keep a list that equals the default from following it.
    static func adding(_ ids: [String], to stored: [String]) -> [String] {
        values.filter { stored.contains($0) || ids.contains($0) }
            + stored.filter { !values.contains($0) && !retiredValues.contains($0) }
    }

    /// Whether `stored` is a copy of the first default list (``firstDefaults``), retired ids aside: a list
    /// written while that was the default. Since #77190 the default is the profile alone and an unpinned media
    /// hub or Downloads still shows while it has something to show, which is how the first default's buttons
    /// showed, so such a copy follows today's default.
    static func isFirstDefaultCopy(_ stored: [String]) -> Bool {
        stored.filter { !retiredValues.contains($0) } == firstDefaults.filter { !retiredValues.contains($0) }
    }
}

extension SettingsController {
    /// The marker of joined button `id` (``BrowserToolbarButtonsSetting/joinedDefaults``).
    static func browserToolbarJoinedKey(_ id: String) -> String { "browserToolbarJoinedDefault.\(id)" }

    /// Once per button that joined the default list (``BrowserToolbarButtonsSetting/joinedDefaults``), at launch:
    /// a stored `browser.toolbarButtons` that lacks it gains it, so a person who shaped the list before the button
    /// existed sees it as a new install does. The marker makes it once: an unpin after this pass stays. A list that
    /// ends up equal to the default is removed (the key follows the default again); a managed list is the
    /// organization's and is left alone; no stored list needs nothing. Returns the buttons it pinned.
    @discardableResult
    public func addJoinedBrowserToolbarDefaults(marker: UserDefaults) async throws -> [String] {
        let pending = BrowserToolbarButtonsSetting.joinedDefaults.filter { !marker.bool(forKey: Self.browserToolbarJoinedKey($0)) }
        guard !pending.isEmpty else { return [] }
        let path = BrowserToolbarButtonsSetting.configPath
        var added: [String] = []
        if managedKeys[path.joined(separator: ".")] == nil, case .array(let items)? = try await file.value(at: path) {
            let stored = items.compactMap(\.stringValue)
            added = pending.filter { !stored.contains($0) }
            if !added.isEmpty {
                let next = BrowserToolbarButtonsSetting.adding(added, to: stored)
                if next == BrowserToolbarButtonsSetting.fallback || BrowserToolbarButtonsSetting.isFirstDefaultCopy(stored) {
                    try await removePruning(path)
                } else {
                    try await file.set(.array(next.map(JSONValue.string)), at: path)
                    await reloadAfterWrite()
                }
            }
        }
        for id in pending { marker.set(true, forKey: Self.browserToolbarJoinedKey(id)) }
        return added
    }
}
