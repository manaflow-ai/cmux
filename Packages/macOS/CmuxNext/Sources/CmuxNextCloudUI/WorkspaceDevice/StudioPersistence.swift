import CmuxNextWakeups
import Foundation

/// A single local save can release several turns. Edits made during the
/// write belong to the next save, even if they came from the same tab.
struct StudioSave {
    let id = StudioKey.make()
    let turns: [String: String]
}

extension StudioDevice {
    func persist() {
        outstandingChanges = true
        saveTask.schedule(after: .milliseconds(130)) { @MainActor [weak self] in
            self?.flush()
        }
    }

    func flush() {
        guard outstandingChanges, saving == nil else { return }
        guard !scope.isEmpty, bridgeAlive, link != .recovery, link != .unpaired else {
            restoreStagedDrafts()
            return
        }
        saveTask.cancel()
        let snapshot = StudioSave(turns: stagedTurns)
        saving = snapshot
        outstandingChanges = false
        let id = snapshot.id
        bridge.save(layout, receipt: id) { [weak self] in self?.saveFailed(id) }
    }

    func didSave(_ id: String) {
        guard let snapshot = saving, snapshot.id == id else { return }
        saving = nil
        if !warning.isEmpty {
            warning = ""
            refreshPages()
        }
        for (tabID, turnID) in snapshot.turns {
            guard stagedTurns[tabID] == turnID, tab(tabID)?.pending?.id == turnID else { continue }
            stagedTurns[tabID] = nil
            if online { deliver(tabID) }
            else { returnToDraft(tabID) }
        }
        if outstandingChanges { flush() }
    }

    func saveFailed(_ id: String) {
        guard saving?.id == id else { return }
        interruptSaves()
        warning = "This Mac couldn’t save your changes. Check free disk space before closing cmux."
        refreshPages()
    }

    func interruptSaves() {
        if saving != nil { outstandingChanges = true }
        saving = nil
        restoreStagedDrafts()
    }

    func restoreStagedDrafts() {
        let staged = stagedTurns
        stagedTurns.removeAll()
        for (key, turn) in staged where tab(key)?.pending?.id == turn {
            returnToDraft(key)
        }
    }
}
