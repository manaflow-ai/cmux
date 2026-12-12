import Darwin
import notify
import Dispatch
import Foundation

/// The notes the two copies of an update hand-off pass (RFD 0082 path 1): Darwin notifications named for the old
/// copy's pid, `com.cmuxterm.next.handoff.<old pid>.<note>`, and each copy's watch on the other's exit. A note
/// carries nothing but its name; any process of this user can post one, so a note only ever moves a copy to an
/// outcome it could reach on its own (a fallback, or a step the state machine allows next).
@MainActor
final class UpdateHandoffNotes {
    enum Note: String, CaseIterable {
        /// The new copy restored its windows, held invisible.
        case ready
        /// The old copy starts leaving: the new copy shows its windows.
        case leaving
        /// The new copy's windows are on screen.
        case shown
        /// The old copy fell back or its quit was refused: the new copy exits.
        case abort
    }

    let oldPID: pid_t
    private var tokens: [Int32] = []
    private var exitSource: (any DispatchSourceProcess)?

    init(oldPID: pid_t) {
        self.oldPID = oldPID
    }

    static func name(_ note: Note, oldPID: pid_t) -> String {
        "com.cmuxterm.next.handoff.\(oldPID).\(note.rawValue)"
    }

    func post(_ note: Note) {
        _ = notify_post(Self.name(note, oldPID: oldPID))
    }

    /// Calls `heard` on the main queue for each of `notes`, until ``stop()``.
    func listen(_ notes: [Note], heard: @escaping @MainActor (Note) -> Void) {
        for note in notes {
            var token: Int32 = 0
            let status = notify_register_dispatch(Self.name(note, oldPID: oldPID), &token, .main) { _ in
                MainActor.assumeIsolated { heard(note) }
            }
            if status == NOTIFY_STATUS_OK { tokens.append(token) }
        }
    }

    /// Calls `exited` on the main queue once `pid` exits (at once when it is gone already).
    func watchExit(of pid: pid_t, exited: @escaping @MainActor () -> Void) {
        guard kill(pid, 0) == 0 || errno == EPERM else {
            DispatchQueue.main.async { MainActor.assumeIsolated { exited() } }
            return
        }
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        source.setEventHandler { MainActor.assumeIsolated { exited() } }
        source.resume()
        exitSource = source
    }

    func stop() {
        tokens.forEach { notify_cancel($0) }
        tokens = []
        exitSource?.cancel()
        exitSource = nil
    }
}
