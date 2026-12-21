#if os(iOS)
import Foundation

/// Writing what `NativeBrowserTabs` keeps between launches (`NativeBrowserTabsDisk`): only the
/// rows that changed, off the main thread, no more often than the disk's pace.
extension NativeBrowserTabs {
    private var hasUnsaved: Bool {
        !entries.changed.isEmpty || !placed.changed.isEmpty || !unsavedMacs.isEmpty || !chosen.changed.isEmpty || placedUnderUnsaved
    }

    /// Something kept between launches may have changed. With a pace, the first change is written
    /// at once and the changes of the next `pace` in one write after it: a Mac that lists
    /// hundreds of tabs new to this iPhone is a write every `pace`, not one per tab.
    func setNeedsSave() {
        guard hasUnsaved else { return }
        guard let pace = disk.pace else {
            let changes = takeUnsaved()
            writes += 1
            wrote(changes, disk.save(changes))
            return
        }
        guard saving == nil else { return }
        // task-owner: the one writer, so an earlier write never lands over a later one. It ends
        // when a pace passes with nothing new, or after a write that failed (its rows wait for
        // the next change: a disk that keeps failing is tried once a pace at most, and only when
        // something changes). Cancelled (`saveSoon`), it waits for no pace.
        saving = Task { @MainActor [weak self] in
            while let self, self.hasUnsaved {
                let changes = self.takeUnsaved()
                self.writes += 1
                let save = self.disk.save
                let outcome = await Task.detached(priority: .utility, operation: { save(changes) }).value
                self.wrote(changes, outcome)
                try? await Task.sleep(for: pace)
                if outcome == .failed { break }
            }
            self?.saving = nil
        }
    }

    /// The rows that changed since the last write took them, as they are now.
    private func takeUnsaved() -> NativeBrowserTabsDisk.Changes {
        var changes = NativeBrowserTabsDisk.Changes()
        for key in entries.takeChanged() {
            if let entry = entries[key] { changes.entries.append((key, entry)) } else { changes.entriesGone.append(key) }
        }
        for key in placed.takeChanged() {
            if let seen = placed.seen[key] { changes.placed.append((key, seen)) } else { changes.placedGone.append(key) }
        }
        changes.macs = Array(unsavedMacs)
        unsavedMacs = []
        for key in chosen.takeChanged() {
            if let target = chosen[key] { changes.chosen.append((key, target)) } else { changes.chosenGone.append(key) }
        }
        if placedUnderUnsaved { changes.placedUnder = placedUnder }
        placedUnderUnsaved = false
        return changes
    }

    private func wrote(_ changes: NativeBrowserTabsDisk.Changes, _ outcome: NativeBrowserTabsDisk.Outcome) {
        switch outcome {
        case .saved:
            // The database holds what an older build kept in the preferences: it goes from there.
            guard clearsOlder else { return }
            clearsOlder = false
            disk.clearOlder()
        case .failed:
            // They wait for the next write, with whatever changed since.
            entries.setChanged(changes.entries.map { $0.key } + changes.entriesGone)
            placed.setChanged(changes.placed.map { $0.key } + changes.placedGone)
            unsavedMacs.formUnion(changes.macs)
            chosen.setChanged(changes.chosen.map { $0.key } + changes.chosenGone)
            if changes.placedUnder != nil { placedUnderUnsaved = true }
        case .lost:
            setAllUnsaved()
        }
    }

    /// Everything kept is written again: it came from an older build, or the database is new.
    func setAllUnsaved() {
        entries.setAllChanged()
        placed.setAllChanged()
        unsavedMacs.formUnion(seededMacs)
        chosen.setAllChanged()
        placedUnderUnsaved = placedUnder != nil
    }

    /// The app goes to the background: what is not written yet is written now, not after the pace.
    public func saveSoon() {
        setNeedsSave()
        saving?.cancel()
    }

    /// Returns when the database holds every change made so far (tests).
    func saved() async {
        saveSoon()
        await saving?.value
    }
}
#endif
