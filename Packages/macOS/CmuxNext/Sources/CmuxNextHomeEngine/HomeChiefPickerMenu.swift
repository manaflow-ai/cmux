import AppKit
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextSettings

/// Populate Chief's menus from the connected host without mutating its settings.
@MainActor
enum HomeChiefPickerMenu {
    /// `values` (value, title), and the current value kept even when it is not one of them (titled by
    /// `title`). While nothing is chosen the `standing` row is selected: the picker says what runs
    /// ("Opus 5.5", "Medium"), with no "Default" item (Lucas 2026-12-08: "don't show default anywhere").
    /// A `head` item (value nil: clears the field) comes first when `headed` (Speed's Standard), when
    /// there is no row at all, or on a pinned FFI older than the standing rows (its "Default (…)").
    /// Rust's `chief_settings.popupItems`.
    static func fill(_ button: NSPopUpButton, _ values: [(value: String, title: String)], current: String?, standing: String?,
                     head: String, headed: Bool = false, title: (String) -> String = { $0 }) {
        button.removeAllItems()
        let popup = HomeChiefCardRules.popupItems(values, current: current, currentTitle: current.map(title), standing: standing)
        let headed = headed || popup.selectedItem == nil || popup.items.isEmpty
        if headed {
            button.addItem(withTitle: head)
            button.lastItem?.representedObject = nil
        }
        for item in popup.items {
            // Added as items, not by title: two ids can read as one name, and addItem(withTitle:) keeps only one.
            let entry = NSMenuItem(title: item.title, action: nil, keyEquivalent: "")
            entry.representedObject = item.value
            // A value shown by a name keeps its id where a person can still find it.
            entry.toolTip = item.toolTip
            button.menu?.addItem(entry)
        }
        button.selectItem(at: headed ? popup.selected : popup.selectedItem ?? 0)
    }

    /// The brain owns the list. A paired Chief may have completely different providers.
    static func showCompactor(_ compactor: NSPopUpButton, snapshot: HomeChiefSnapshot, source: any HomeChiefEngineSource) {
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
}

extension HomeChiefSettingsView {
    func cancelSummaryRead() {
        summaryRead?.cancel()
        summaryRead = nil
    }

    /// An accepted write can precede acpmux's first model list. Keep the menu
    /// usable while the list loads. Never resend the write or adopt other settings.
    func refreshSummaryModels(after snapshot: HomeChiefSnapshot) {
        guard let harness = snapshot.compactorHarness, snapshot.compactorModel == nil,
              snapshot.compactors.contains(where: { $0.harness == harness && $0.catalogEmpty == true }) else { return }
        let source = source
        // task-owner: a new pick, host switch or closed card cancels these three reads.
        summaryRead = Task { [weak self] in
            for seconds in [1, 2, 4] {
                do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
                guard !Task.isCancelled, self != nil else { return }
                let answer = await Task.detached { try? await source.read() }.value
                guard !Task.isCancelled, let self, var current = shownEngine,
                      current.compactorHarness == harness, current.compactorModel == nil else { return }
                guard let answer, !answer.compactors.isEmpty else { continue }
                guard answer.compactorHarness == harness, answer.compactorModel == nil else { return }
                guard answer.compactors.contains(where: { $0.harness == harness && $0.model == nil && $0.catalogEmpty != true }) else { continue }
                current.compactors = answer.compactors
                shownEngine = current
                HomeChiefPickerMenu.showCompactor(compactor, snapshot: current, source: source)
                return
            }
        }
    }
}
