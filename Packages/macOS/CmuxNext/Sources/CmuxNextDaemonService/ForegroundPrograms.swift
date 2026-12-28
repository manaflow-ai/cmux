public import CmuxNextDaemon
import Foundation

/// Which program runs in each terminal, asked without starting one.
public enum ForegroundPrograms {
    /// Each local terminal's foreground program by surface, for `session.transfer.list`'s
    /// `idle` and `foreground_program`, asked at once with a short deadline. A nil program:
    /// its shell only. A terminal missing from it did not answer or reported no foreground,
    /// so a taker treats it as busy: a move ends it, so unlike a close, no answer is not idle.
    /// A terminal whose shell waits to start (`relaunch.on_show`) runs none, and the read leaves it so. The daemon says
    /// which ones wait: the tree here can be older than a start, whose program must not end. A daemon that cannot say it
    /// would start the shell, so the ones the tree has as waiting are not asked then and stay out.
    /// Under the tree from before a reconnect no terminal is asked: a number in it can be another tab's now.
    @MainActor public static func read(_ surfaces: [String], over connection: DaemonConnection?, in store: DaemonStore) async -> [String: String?] {
        guard let connection, store.liveTreeEpoch == store.connectionEpoch else { return [:] }
        let saysParked = store.identity?.supports(DaemonCapability.processInfoParked.rawValue) == true
        let terminals = surfaces.compactMap { surface in UInt64(surface).map { (surface, SurfaceID(rawValue: $0)) } }
            .filter { saysParked || store.tab(surface: $0.1).map { $0.dead && $0.relaunch?.onShow == true } != true }
        return await withTaskGroup(of: (String, String??).self) { group in
            for (surface, id) in terminals {
                group.addTask {
                    guard var read = TerminalProcessInfoRequest(reading: id) else { return (surface, nil) }
                    read.start = saysParked ? false : nil
                    let info = try? await connection.request(read, timeout: .milliseconds(500))
                    if info?.parked == true { return (surface, .some(nil)) }
                    guard let info, info.foregroundExecutable?.isEmpty == false else { return (surface, nil) }
                    return (surface, .some(info.runningProgram))
                }
            }
            var programs: [String: String?] = [:]
            for await (surface, program) in group {
                if let program { programs[surface] = .some(program) }
            }
            return programs
        }
    }
}
