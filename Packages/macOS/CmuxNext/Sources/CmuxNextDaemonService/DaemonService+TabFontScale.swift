import CmuxNextDaemon

// A terminal's font zoom lives on its tab record (`tab.update` zoom, the font scale; state-ownership.md 2) on
// daemons with state resources. The view cache applies and observes it (`TabContentCache+FontScale`); the save
// is the daemon's.
extension DaemonService {
    /// Saves `scale` on the record of tab `key` when it differs from the record's by `same` (the terminal view's
    /// own rounding, `TerminalFontScale.sameScale`).
    public func saveFontScale(_ scale: Double?, tab key: String, same: (Double?, Double?) -> Bool) {
        guard store.servesStateResources, let tab = store.tab(id: key),
              let resource = tab.resourceID, !same(tab.zoom, scale) else { return }
        let zoom: FieldUpdate<Double> = scale.map(FieldUpdate.set) ?? .clear
        send("tab.update") { try await $0.state.updateTabRecord(resource, zoom: zoom) }
    }
}
