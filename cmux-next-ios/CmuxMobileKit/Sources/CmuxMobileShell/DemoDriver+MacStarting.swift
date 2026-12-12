#if os(iOS) && DEBUG
import CmuxMobileModel
import Foundation

/// `-cmux-mobile-demo retry-mac-starting[-cached|-restoring]`: cmux on the Mac is still starting while the
/// phone waits for its workspaces (the cold Mac app, T16; `MacStarting`). The Mac's host says so on the
/// list's channel; here the mock store holds that state, as `LiveCoordinator.macStarting` sets it live.
/// - `retry-mac-starting`: nothing kept for the Mac: the placeholder rows say "Starting cmux on Demo Mac 1…".
/// - `retry-mac-starting-restoring`: the same, a step later: "Restoring workspaces on Demo Mac 1…".
/// - `retry-mac-starting-cached`: the rows this phone kept, dimmed, under "Restoring workspaces on Demo Mac 1…".
/// - `retry-mac-starting-ready`: starts as `retry-mac-starting`, then the Mac answers after 16 s, past the list's
///   quiet bound (10 s), so the note shows and then goes.
/// The list says nothing for the first 10 s of a wait (`QuietStatusGate`), as for any load.
extension DemoDriver {
    nonisolated static let macStartingNames: Set<String> = [
        "retry-mac-starting", "retry-mac-starting-restoring", "retry-mac-starting-cached", "retry-mac-starting-ready",
    ]

    func macStarting(_ name: String) async {
        let store = shell.store
        shell.tab = .workspaces
        let rows = store.workspaces
        let online = store.teams.flatMap(\.macs).filter(\.isOnline).map(\.id)
        guard let mac = online.first else { return }
        let kept = name == "retry-mac-starting-cached"
        if !kept { store.workspaces = rows.filter { $0.macID != mac } }
        var machine = MacDataMachine()
        if kept { machine.handle(.restored(count: rows.filter { $0.macID == mac }.count, savedAt: Date(timeIntervalSinceNow: -3_600))) }
        machine.handle(.connecting)
        store.macData[mac] = machine
        for other in online where other != mac {
            var live = MacDataMachine()
            live.handle(.received(count: rows.filter { $0.macID == other }.count))
            store.macData[other] = live
        }
        store.tracksMacData = true
        let restoring = name == "retry-mac-starting-restoring" || kept
        store.setMacStarting(MacStarting(step: restoring ? .restoring : .starting, waitedMs: restoring ? 12_000 : nil), macID: mac)
        guard name == "retry-mac-starting-ready" else { return }
        try? await Task.sleep(for: .seconds(16))
        store.workspaces = rows
        store.macData[mac]?.handle(.received(count: rows.filter { $0.macID == mac }.count))
        store.setMacStarting(nil, macID: mac)
    }
}
#endif
