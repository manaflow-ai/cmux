public import CmuxNextCompat
import CmuxNextWakeups
import Foundation

/// Bridges ``UpdaterService`` and ``UpdateSpanNotes`` to ``UpdatedCardDataSource`` for
/// `CmuxNextUpdatedCard` without extending ``UpdaterService``.
@MainActor
public final class UpdaterCardDataSource: UpdatedCardDataSource {
    private weak var updater: UpdaterService?
    private let relaunchedBehind: @MainActor () -> Bool
    private let span: UpdateSpanNotes
    private var highlights: UpdateHighlights?
    private var task: Task<Void, Never>?
    private var onUpdate: (@MainActor (UpdatedCardText?, Bool) -> Void)?

    public init(updater: UpdaterService?, relaunchedBehind: @escaping @MainActor () -> Bool) {
        self.updater = updater
        self.relaunchedBehind = relaunchedBehind
        self.span = UpdateSpanNotes(whatsNew: updater?.whatsNew)
    }

    public func start(onUpdate: @escaping @MainActor (UpdatedCardText?, Bool) -> Void) {
        self.onUpdate = onUpdate
        if let initial = updater?.surfaceHighlights(updated: true) {
            highlights = initial
            load(initial)
            emit()
        }
        // task-owner: this data source's; cancelled in cancel().
        // main-hop-allow: the card's words follow the updater's highlights; each change sets the card's text once
        // (a handful per update), and the observation it awaits fires only when the highlights change.
        task = Task { @MainActor [weak self] in
            for await highlights in ObservationStream({ [weak self] in self?.updater?.surfaceHighlights(updated: true) }) {
                guard let self else { return }
                self.highlights = highlights
                if let highlights { load(highlights) }
                emit()
            }
        }
    }

    private func load(_ highlights: UpdateHighlights) {
        span.load(highlights.changelog, from: updater?.changelogNotes) { [weak self] in self?.emit() }
    }

    private func emit() {
        let text = highlights.map { UpdatedCardText($0, background: relaunchedBehind(), span: span.notes, spanLoaded: span.loaded) }
        onUpdate?(text, span.loaded)
    }

    public func cancel() {
        task?.cancel()
        span.cancel()
        onUpdate = nil
    }
}
