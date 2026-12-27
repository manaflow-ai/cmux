public import CmuxNextDaemon
import Foundation

/// Which program runs in each terminal, asked without starting one.
public enum ForegroundPrograms {
    /// Each local terminal's foreground program by surface, for `session.transfer.list`'s
    /// `idle` and `foreground_program`, asked at once with a short deadline. A nil program:
    /// its shell only. A terminal missing from it did not answer or reported no foreground,
    /// so a taker treats it as busy: a move ends it, so unlike a close, no answer is not idle.
    /// A terminal whose shell waits to start (`relaunch.on_show`) runs none and is not asked: the read would start it.
    /// The tree from before a reconnect does not say which ones wait, so under it no terminal is asked.
    @MainActor public static func read(_ surfaces: [String], over connection: DaemonConnection?, in store: DaemonStore) async -> [String: String?] {
        guard let connection, store.liveTreeEpoch == store.connectionEpoch else { return [:] }
        let terminals = surfaces.compactMap { surface in UInt64(surface).map { (surface, SurfaceID(rawValue: $0)) } }
        let waiting = Set(terminals.filter { store.tab(surface: $0.1).map { $0.dead && $0.relaunch?.onShow == true } ?? false }.map(\.0))
        return await withTaskGroup(of: (String, String??).self) { group in
            for (surface, id) in terminals where !waiting.contains(surface) {
                group.addTask {
                    let info = await connection.readProcessInfo(id, timeout: .milliseconds(500))
                    guard let info, info.foregroundExecutable?.isEmpty == false else { return (surface, nil) }
                    return (surface, .some(info.runningProgram))
                }
            }
            var programs = Dictionary(uniqueKeysWithValues: waiting.map { ($0, String?.none) })
            for await (surface, program) in group {
                if let program { programs[surface] = .some(program) }
            }
            return programs
        }
    }
}
