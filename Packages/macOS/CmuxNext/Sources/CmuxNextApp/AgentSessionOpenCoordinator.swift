import CmuxNextActions
import Foundation

/// Bounds the app-side lifetime of `cmux agent open` callers.
///
/// The CLI waits for the action result, so every duplicate request otherwise
/// leaves another CLI process alive until the daemon answers. A session has one
/// open operation at a time, and unrelated sessions share a small admission
/// budget so a burst cannot turn into an unbounded process farm.
@MainActor
final class AgentSessionOpenCoordinator {
    static let maxInFlight = 16
    static let busyMessage = "agent open is busy; retry after an existing open finishes"

    struct Key: Hashable {
        let session: String
        let host: String
    }

    struct Reservation: Hashable {
        fileprivate let key: Key
        fileprivate let id: UUID
    }

    enum Admission {
        case existing(ActionResultWork)
        case reserved(Reservation)
        case refused
    }

    private struct Entry {
        let id: UUID
        var work: ActionResultWork?
    }

    private var entries: [Key: Entry] = [:]

    func admit(session: String, host: String?) -> Admission {
        let key = Key(session: session, host: host ?? "")
        if let entry = entries[key] {
            if let work = entry.work { return .existing(work) }
            return .refused
        }
        guard entries.count < Self.maxInFlight else { return .refused }
        let reservation = Reservation(key: key, id: UUID())
        entries[key] = Entry(id: reservation.id, work: nil)
        return .reserved(reservation)
    }

    func attach(_ work: ActionResultWork, to reservation: Reservation) {
        guard entries[reservation.key]?.id == reservation.id else { return }
        entries[reservation.key]?.work = work
        let key = reservation.key, id = reservation.id
        Task { @MainActor [weak self] in
            _ = await work.value
            self?.finish(key: key, id: id)
        }
    }

    func cancel(_ reservation: Reservation) {
        finish(key: reservation.key, id: reservation.id)
    }

    private func finish(key: Key, id: UUID) {
        guard entries[key]?.id == id else { return }
        entries.removeValue(forKey: key)
    }
}
