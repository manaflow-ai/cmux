import CmuxNextCompat
import CmuxNextMobile
import Foundation

extension IPhoneHostService {
    /// Follows the app's connection to its Chief owner (`read`, observed): hostd hears where the owner listens
    /// once the app is connected to it, and again when it moves (``MobileHostSupervisor/setChiefSocket(_:serial:)``).
    /// A hostd started before the owner connected otherwise keeps a socket it worked out itself for as long as
    /// it runs.
    ///
    /// Stop condition: the task lives as long as the app; ``stop()`` cancels it (`followingChief`).
    public func followChief(_ read: @escaping @MainActor @Sendable () -> ObjectIdentifier?) {
        followingChief?.cancel()
        // task-owner: IPhoneHostService.followingChief; event-driven (Observation), cancelled by stop().
        followingChief = Task { [weak self] in
            for await _ in ObservationStream(read) {
                await self?.sendChiefPlacement()
            }
        }
    }

    /// Reads where the Chief owner listens now and sends it to hostd, counted in read order. An app with no
    /// Chief of its own sends nothing: hostd is as before.
    func sendChiefPlacement() async {
        guard let chief = dependencies?.chief else { return }
        chiefSerial &+= 1
        let serial = chiefSerial
        let socket = await chief()?.socket
        await supervisor.setChiefSocket(socket, serial: serial)
    }
}
