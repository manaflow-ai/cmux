import AppKit
import CmuxNextCompat
import Foundation

/// The one "the user left the app" observer of the history writers of a notification center. It flushes only the
/// writers that asked for it (``BrowserHistoryWriter``: a page shown now or since the last leave, or with a change
/// not written yet), so a Cmd-Tab away costs the pages that can have moved, not every live page. Before, each page
/// had its own observer and every page (hidden ones too) measured its scroll with a script round trip and probed
/// for private fields on each leave: 2,957 pages in one person's session.
final class BrowserHistoryLeaveFlush {
    private static var byCenter: [ObjectIdentifier: BrowserHistoryLeaveFlush] = [:]

    /// `writer` of `center` is flushed at the next leave (`wants`), or not. One observer per center, held while a
    /// writer of it is armed.
    static func set(_ writer: BrowserHistoryWriter, wants: Bool, center: NotificationCenter) {
        let key = ObjectIdentifier(center)
        if let flush = byCenter[key] { return flush.set(writer, wants: wants) }
        guard wants else { return }
        let flush = BrowserHistoryLeaveFlush(center: center)
        byCenter[key] = flush
        flush.set(writer, wants: true)
    }

    /// The writers the next leave of `center` flushes (tests).
    static func armedCount(_ center: NotificationCenter) -> Int { byCenter[ObjectIdentifier(center)]?.armed.count ?? 0 }

    private final class Entry {
        weak var writer: BrowserHistoryWriter?
        init(_ writer: BrowserHistoryWriter) { self.writer = writer }
    }

    private let center: NotificationCenter
    /// The writers the next leave flushes.
    private var armed: [ObjectIdentifier: Entry] = [:]
    /// Held while a writer is armed: a center with none observes nothing.
    private var observer: MainActorObservation?

    private init(center: NotificationCenter) {
        self.center = center
    }

    private func set(_ writer: BrowserHistoryWriter, wants: Bool) {
        let key = ObjectIdentifier(writer)
        if wants {
            guard armed[key]?.writer !== writer else { return }
            armed[key] = Entry(writer)
            if observer == nil {
                observer = MainActorObservation(NSApplication.didResignActiveNotification, center: center) { [weak self] in
                    self?.appDidResignActive()
                }
            }
        } else {
            guard armed.removeValue(forKey: key) != nil else { return }
            endIfIdle()
        }
    }

    /// No writer is armed: the center's observer goes.
    private func endIfIdle() {
        guard armed.isEmpty else { return }
        observer = nil
        Self.byCenter[ObjectIdentifier(center)] = nil
    }

    /// The user left the app: each armed writer saves its page (with the scroll position measured).
    private func appDidResignActive() {
        // Each armed writer is visited (``ObservationWork``): a leave costs the pages shown or changed, not every page.
        ObservationWork.visited(armed.count, "BrowserHistoryLeaveFlush.leave")
        // A writer released without `cancel()` leaves its entry: dropped here.
        for (key, entry) in armed where entry.writer == nil { armed[key] = nil }
        for writer in armed.values.compactMap(\.writer) { writer.leaveFlush() }
        endIfIdle()
    }
}
