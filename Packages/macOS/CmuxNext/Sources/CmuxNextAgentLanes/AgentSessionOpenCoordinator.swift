import CmuxNextActions
import Foundation

/// Bounds the app-side lifetime of `cmux agent open` callers.
///
/// The CLI waits for the action result, so every duplicate request otherwise
/// leaves another CLI process alive until the daemon answers. A session has one
/// open operation at a time, and unrelated sessions share a small admission
/// budget so a burst cannot turn into an unbounded process farm.
@MainActor
public final class AgentSessionOpenCoordinator {
    public static let maxInFlight = 16
    public static let busyMessage = "agent open is busy; retry after an existing open finishes"

    public struct Key: Hashable {
        let session: String
        let host: String
    }

    public struct Reservation: Hashable {
        fileprivate let key: Key
        fileprivate let id: UUID
    }

    public enum Admission {
        case existing(ActionResultWork)
        case reserved(Reservation)
        case refused
    }

    private struct Entry {
        let id: UUID
        var work: ActionResultWork?
    }

    private var entries: [Key: Entry] = [:]

    public init() {}

    public func admit(session: String, host: String?) -> Admission {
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

    public func start(session: String, host: String?, refused: @autoclosure () -> any Error,
                      make: () throws -> ActionResultWork) throws -> ActionResultWork {
        switch admit(session: session, host: host) {
        case .existing(let work):
            return work
        case .refused:
            throw refused()
        case .reserved(let reservation):
            do {
                let work = try make()
                attach(work, to: reservation)
                return work
            } catch {
                cancel(reservation)
                throw error
            }
        }
    }

    public func attach(_ work: ActionResultWork, to reservation: Reservation) {
        guard entries[reservation.key]?.id == reservation.id else { return }
        entries[reservation.key]?.work = work
        let key = reservation.key, id = reservation.id
        Task { [weak self] in
            _ = await work.value
            self?.finish(key: key, id: id)
        }
    }

    public func cancel(_ reservation: Reservation) {
        finish(key: reservation.key, id: reservation.id)
    }

    private func finish(key: Key, id: UUID) {
        guard entries[key]?.id == id else { return }
        entries.removeValue(forKey: key)
    }
}
