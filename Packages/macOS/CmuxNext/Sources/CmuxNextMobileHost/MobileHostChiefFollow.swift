import CmuxNextCompat
import CmuxNextMobile
import Foundation

/// Tells hostd where the app's Chief owner listens, once the app is connected to it and again when it moves
/// (``MobileHostSupervisor/setChiefSocket(_:serial:)``). A hostd started before the owner connected otherwise
/// keeps a socket it worked out itself for as long as it runs, and refuses every phone's Chief channel when
/// the owner listens in another folder.
@MainActor
final class MobileHostChiefFollow {
    private var following: Task<Void, Never>?
    /// Counts the reads sent to hostd: an older read never replaces a newer one.
    private var serial: UInt64 = 0

    /// Follows the app's connection to the owner (`connection`, observed) and calls `send` at once and on each change.
    ///
    /// Stop condition: the task lives as long as the app; ``stop()`` cancels it.
    func follow(_ connection: @escaping @MainActor @Sendable () -> ObjectIdentifier?, send: @escaping @MainActor () async -> Void) {
        following?.cancel()
        // task-owner: MobileHostChiefFollow.following; event-driven (Observation), cancelled by stop().
        following = Task {
            for await _ in ObservationStream(connection) { await send() }
        }
    }

    func stop() {
        following?.cancel()
        following = nil
    }

    /// Reads where the owner listens now and sends it to hostd. An app with no Chief of its own sends
    /// nothing: hostd is as before.
    func send(_ placement: (@MainActor () async -> MobileHostChiefPlacement?)?, to supervisor: MobileHostSupervisor) async {
        guard let placement else { return }
        serial &+= 1
        let read = serial
        await supervisor.setChiefSocket(await placement()?.socket, serial: read)
    }
}
