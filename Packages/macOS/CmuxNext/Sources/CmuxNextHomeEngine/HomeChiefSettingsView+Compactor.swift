import AppKit
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextSettings

extension HomeChiefSettingsView {
    /// The brain owns the list. A paired Chief may have completely different providers.
    func showCompactor(_ snapshot: HomeChiefSnapshot) {
        compactor.removeAllItems()
        let particleOpen = DesignSettings.shared.releaseGate("particleInferenceRelease")
        let options = snapshot.compactors.filter { particleOpen || $0.particle != true }
        let enabled = source.choosesHarness && source.supportsCompactor && !options.isEmpty
        compactor.superview?.isHidden = !enabled
        guard enabled else { return }

        compactor.addItem(withTitle: HomeEngineStrings.automaticModel)
        var selected = 0
        for option in options {
            let item = NSMenuItem(title: option.name, action: nil, keyEquivalent: "")
            item.representedObject = option
            item.toolTip = [option.harness, option.model].compactMap { $0 }.joined(separator: " · ")
            compactor.menu?.addItem(item)
            if option.harness == snapshot.compactorHarness, option.model == snapshot.compactorModel {
                selected = compactor.numberOfItems - 1
            }
        }
        // A manual pick, or a provider removed since the pick, must not look like Automatic.
        let saved = [snapshot.compactorHarness, snapshot.compactorModel].compactMap { $0 }
        let hidden = !particleOpen && snapshot.compactors.contains { $0.harness == snapshot.compactorHarness && $0.particle == true }
        if selected == 0, !saved.isEmpty {
            let name = hidden ? HomeEngineStrings.savedUnavailable : saved.joined(separator: " · ")
            let item = NSMenuItem(title: name, action: nil, keyEquivalent: "")
            item.isEnabled = false
            compactor.menu?.addItem(item)
            selected = compactor.numberOfItems - 1
        }
        compactor.selectItem(at: selected)
    }

    @discardableResult
    func pickCompactor() -> Task<Void, Never>? {
        guard let item = compactor.selectedItem else { return nil }
        let option = item.representedObject as? ChiefEngineReport.Compactor
        guard option != nil || compactor.indexOfSelectedItem == 0 else { return nil }
        // One write also clears a previous route's speed tier (e.g. Codex Fast).
        return pick(["compactor_harness": option?.harness, "compactor_model": option?.model, "compactor_speed": nil])
    }
}
