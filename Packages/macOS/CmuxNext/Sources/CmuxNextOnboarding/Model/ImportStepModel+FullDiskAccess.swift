import Foundation

/// Safari's Full Disk Access. The grant goes to the helper that reads Safari's files
/// (``CmuxNextBrowserImport/ProtectedFileReader``), never to cmux: macOS ties the grant to the
/// process it checked, so a grant to cmux would only reach Safari's files after cmux quit and
/// reopened. Open Settings opens the Full Disk Access list with the helper's drag panel beside it
/// (``FullDiskAccessHelperPanel``), which says only that small helper restarts; the next detection
/// (the window coming back to the front) reads Safari through the helper with cmux still open, and
/// the import continues in place.
extension ImportStepModel {
    public func openFullDiskAccessSettings() {
        services.openExternal(.systemSettingsFullDiskAccess)
        // task-owner: one holder lookup for the person's click; the panel replaces any earlier one.
        Task { [weak self, services] in
            guard let helper = await services.fullDiskAccessHolder(), let self else { return }
            let panel = fullDiskAccessPanel ?? FullDiskAccessHelperPanel()
            fullDiskAccessPanel = panel
            panel.show(helper: helper)
        }
    }

    /// A detection finished: once Safari reads (or is gone), the drag panel's help is over.
    func fullDiskAccessChecked() {
        guard !needsFullDiskAccess else { return }
        fullDiskAccessPanel?.hide()
    }
}
