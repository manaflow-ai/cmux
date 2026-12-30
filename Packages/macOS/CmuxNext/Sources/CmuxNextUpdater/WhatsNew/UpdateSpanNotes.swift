import AppKit; public import CmuxNextCompat

/// The verified notes of every build an update spans (the index kept on disk first, then the
/// network's), newest first, for the card's change line: skipped nightlies included.
@MainActor
package final class UpdateSpanNotes {
    private static let emptyRefreshInterval: Duration = .seconds(300)
    private weak var whatsNew: WhatsNewCenter?
    private var key = ""
    private var task: Task<Void, Never>?
    package private(set) var notes: [ReleaseNotes] = []
    /// The span's load finished (with notes or none): the card stops showing its loading line.
    package private(set) var loaded = false

    package init(whatsNew: WhatsNewCenter? = nil) { self.whatsNew = whatsNew }

    /// Loads `changelog`'s builds once per span; `onLoad` runs when notes arrive.
    package func load(_ changelog: UpdateHighlights.Changelog, from store: ReleaseNotesStore?, onLoad: @escaping @MainActor () -> Void) {
        let span = "\(changelog.from)..\(changelog.to)"
        guard let store else {
            if key != span || !loaded { key = span; task?.cancel(); notes = []; loaded = true }
            return
        }
        let key = "\(store.notesBase.absoluteString)\u{1}\(store.cache.path)\u{1}\(store.publicKey)\u{1}\(span)"
        guard key != self.key else { return }
        self.key = key
        task?.cancel()
        let cached = whatsNew?.spanNotesCache[key]
        if let cached {
            notes = cached.notes; loaded = true
            guard cached.notes.isEmpty, cached.loadedAt.duration(to: .now) >= Self.emptyRefreshInterval else { return }
        } else {
            notes = []; loaded = false
        }
        let silentIfEmpty = cached != nil
        // task-owner: this loader's; replaced by the next span, cancelled with its island.
        // main-hop-allow: once per update span; the reads await the notes store off the main actor, and the
        // main actor only keeps the list and redraws the card's lines once.
        task = Task { @MainActor [weak self] in
            var index = await store.cachedIndex()
            let needsFetch = index.isEmpty
                || !index.contains(where: { $0.shortVersion == changelog.to })
                || UpdatedCardText.spanBuilds(in: index, of: changelog).isEmpty
            if needsFetch { index = await store.index() }
            var notes: [ReleaseNotes] = []
            for build in UpdatedCardText.spanBuilds(in: index, of: changelog) {
                if let one = await store.notes(for: build) { notes.append(one) }
            }
            guard let self, !Task.isCancelled else { return }
            whatsNew?.spanNotesCache[key] = (notes, .now)
            guard self.key == key, !(silentIfEmpty && notes.isEmpty) else { return }
            self.notes = notes; loaded = true; onLoad()
        }
    }

    package func cancel() { task?.cancel() }
}
