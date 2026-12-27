import AppKit
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextHomeModel
import CmuxNextPageContract
import CmuxNextWakeups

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
    static func showCompactor(_ compactor: HomeChiefQuietPopUpButton, snapshot: HomeChiefSnapshot, source: any HomeChiefEngineSource) {
        compactor.compactTitle = { ($0.representedObject as? ChiefEngineReport.Compactor)?.shortName }
        compactor.removeAllItems()
        let particleOpen = DesignSettings.shared.releaseGate("particleInferenceRelease")
        let options = snapshot.compactors.filter { particleOpen || $0.particle != true }
        let enabled = source.choosesHarness && source.supportsCompactor && (!options.isEmpty || snapshot.canResetCompactor)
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
        compactor.toolTip = compactor.selectedItem?.title
    }

    /// The Harness picker as Settings > Chief's Backend menu (``HomeChiefBackendList``): this Mac's
    /// backends (every one the model picker lists that a Chief can run on), Claude Code selected
    /// while none is chosen, and Connect other models… last. A brain on another host lists the brain's own harnesses.
    static func fillHarness(_ harness: NSPopUpButton, snapshot: HomeChiefSnapshot, shown: HomeChiefEngineTitles,
                            listedAnswer: CmuxNextPageContract.JSONValue?) {
        let titles = Dictionary(shown.harnesses.map { ($0.value, $0.title) }, uniquingKeysWith: { first, _ in first })
        let list: [HomeChiefBackendList.Backend] = if let listedAnswer {
            HomeChiefBackendList.parse(listedAnswer, particleOpen: DesignSettings.shared.releaseGate("particleInferenceRelease")) { id in
                HomeChiefBackendList.displayName(id, given: titles[id], fallback: { _ in id.chiefHarnessName })
            }
        } else {
            shown.harnesses.map { pick in
                HomeChiefBackendList.Backend(
                    id: pick.value,
                    name: HomeChiefBackendList.displayName(pick.value, given: pick.title, fallback: { _ in pick.value.chiefHarnessName })
                )
            }
        }
        let menu = HomeChiefBackendList.options(list, harness: snapshot.harness)
        harness.removeAllItems()
        for row in menu.rows {
            // Added as items, not by title: two ids can read as one name, and addItem(withTitle:) keeps only one.
            let item = NSMenuItem(title: row.unavailable == nil ? row.name : HomeEngineStrings.backendUnavailable(row.name),
                                  action: nil, keyEquivalent: "")
            item.representedObject = row.id
            item.toolTip = row.unavailable ?? (row.name == row.id ? nil : row.id)
            harness.menu?.addItem(item)
        }
        harness.menu?.addItem(.separator())
        let connect = NSMenuItem(title: HomeEngineStrings.connectOtherModels, action: nil, keyEquivalent: "")
        connect.representedObject = HomeChiefSettingsView.connectModels
        harness.menu?.addItem(connect)
        harness.selectItem(at: max(0, menu.rows.firstIndex { $0.id == menu.selected } ?? 0))
    }

    /// An accepted write can precede acpmux's first model list. Keep the menu
    /// usable while the list loads. Never resend the write or adopt other settings.
    static func refreshSummaryModels(in view: HomeChiefSettingsView, after snapshot: HomeChiefSnapshot) -> Task<Void, Never>? {
        guard let harness = snapshot.compactorHarness, snapshot.compactorModel == nil,
              snapshot.compactors.contains(where: { $0.harness == harness && $0.catalogPending == true }) else { return nil }
        let source = view.source
        // task-owner: a new pick, host switch or closed card cancels the remaining reads.
        return Task { [weak view] in
            defer { if !Task.isCancelled { view?.pendingSummaryRead = false } }
            // No catalog event is available from the peer. Only retry a missing
            // list. With 20% jitter the fourth read still follows the 10 s probe.
            var backoff = Backoff(initial: .seconds(1), maximum: .seconds(8))
            for _ in 0..<4 {
                do { try await backoff.wait(owner: "HomeChiefPickerMenu.summaryModels") } catch { return }
                guard !Task.isCancelled, view != nil else { return }
                let answer = await Task.detached(priority: .utility) { try? await source.read() }.value
                guard !Task.isCancelled, let view, var current = view.shownEngine,
                      current.compactorHarness == harness, current.compactorModel == nil else { return }
                guard let answer, !answer.compactors.isEmpty else { continue }
                guard answer.compactorHarness == harness, answer.compactorModel == nil else { return }
                guard answer.compactors.contains(where: { $0.harness == harness && $0.model == nil && $0.catalogPending != true }) else { continue }
                current.compactors = answer.compactors
                view.shownEngine = current
                HomeChiefPickerMenu.showCompactor(view.compactor, snapshot: current, source: source)
                return
            }
        }
    }
}
