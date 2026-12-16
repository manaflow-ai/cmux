import AppKit
import CmuxNextUpdater

/// The verified notes of every build an update spans (the index kept on disk first, then the
/// network's), newest first, for the card's change line: skipped nightlies included.
///
/// Results are cached in memory per `(store, span)` on ``UpdateSpanNotesCache`` (owned by
/// ``UpdaterService``) so newly opened windows hydrate synchronously on their first frame instead of
/// flashing the `"..."` loading dots and re-fetching the index.
@MainActor
final class UpdateSpanNotes {
    /// Empty results (e.g. offline at launch or index not yet published) are reused synchronously so
    /// new windows never flash `"..."`, and only quietly rechecked after this interval.
    private static let emptyRefreshInterval: Duration = .seconds(300)

    private let cache: UpdateSpanNotesCache
    private var spanKey = ""
    private var cacheKey: UpdateSpanNotesCache.Key?
    private var task: Task<Void, Never>?
    private(set) var notes: [ReleaseNotes] = []
    /// The span's load finished (with notes or none): the card stops showing its loading line.
    private(set) var loaded = false

    init(cache: UpdateSpanNotesCache = UpdateSpanNotesCache()) {
        self.cache = cache
    }

    /// Loads `changelog`'s builds once per span; `onLoad` runs when notes arrive.
    func load(_ changelog: UpdateHighlights.Changelog, from store: ReleaseNotesStore?, onLoad: @escaping @MainActor () -> Void) {
        let span = "\(changelog.from)..\(changelog.to)"
        guard let store else {
            guard span != spanKey || cacheKey != nil || !loaded else { return }
            spanKey = span
            cacheKey = nil
            task?.cancel()
            notes = []
            loaded = true
            return
        }
        let cacheKey = UpdateSpanNotesCache.Key(store: store, span: span)
        guard cacheKey != self.cacheKey else { return }
        self.spanKey = span
        self.cacheKey = cacheKey
        task?.cancel()
        if let cached = cache.entry(for: cacheKey) {
            notes = cached.notes
            loaded = true
            guard cached.notes.isEmpty, cached.loadedAt.duration(to: .now) >= Self.emptyRefreshInterval else { return }
            startFetch(changelog: changelog, store: store, cacheKey: cacheKey, silentIfEmpty: true, onLoad: onLoad)
            return
        }
        notes = []
        loaded = false
        startFetch(changelog: changelog, store: store, cacheKey: cacheKey, silentIfEmpty: false, onLoad: onLoad)
    }

    private func startFetch(changelog: UpdateHighlights.Changelog, store: ReleaseNotesStore, cacheKey: UpdateSpanNotesCache.Key,
                            silentIfEmpty: Bool, onLoad: @escaping @MainActor () -> Void) {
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
            cache.store(notes, for: cacheKey)
            guard self.cacheKey == cacheKey else { return }
            if silentIfEmpty && notes.isEmpty { return }
            self.notes = notes
            self.loaded = true
            onLoad()
        }
    }

    func cancel() { task?.cancel() }
}
