#if os(iOS) && DEBUG
import CmuxMobileModel
import CmuxMobileVoice
import UIKit

extension DemoDriver {
    /// An agent starts waiting on the person while cmux is in the background: Chief calls, through
    /// the real watch and rules. On an iPhone the person answers; a Simulator can't ring, so there the
    /// call is answered 2 s later. `CMUX_MOBILE_CALL_WAIT` seconds leave time to go Home or lock.
    func callIncoming() async {
        shell.tab = .chief
        guard await MicrophonePermission().requestAccess() else { return }
        let seconds = ProcessInfo.processInfo.environment["CMUX_MOBILE_CALL_WAIT"].flatMap(Double.init) ?? 8
        // iOS suspends a backgrounded app; this one has something to finish.
        let background = UIApplication.shared.beginBackgroundTask(withName: "call-incoming")
        await pause(seconds)
        guard var workspace = shell.store.workspaces.first(where: { $0.tabs.contains { $0.isAgent && $0.agentStatus != .waiting } }),
              let index = workspace.tabs.firstIndex(where: { $0.isAgent && $0.agentStatus != .waiting }) else { return }
        var tabs = workspace.tabs
        tabs[index].agentStatus = .waiting
        tabs[index].waitingFor = .question
        workspace.tabs = tabs
        let rows = shell.store.workspaces.filter { $0.macID == workspace.macID }.map { $0.id == workspace.id ? workspace : $0 }
        shell.store.updateWorkspaces(macID: workspace.macID, rows: rows)
        #if targetEnvironment(simulator)
        for _ in 0..<20 where !SimulatorCallProvider.shared.isRinging { await pause(0.5) }
        await pause(2)
        SimulatorCallProvider.shared.answer()
        #endif
        await pause(12)
        UIApplication.shared.endBackgroundTask(background)
    }

    /// The call placed from `call-scope`'s page goes on hold as another phone call would put it,
    /// 4 s after it connects, and comes back 20 s later unless resumed. Simulator only: on an iPhone, take another call.
    func callHeld() async {
        await callScope()
        #if targetEnvironment(simulator)
        for _ in 0..<120 {
            await pause(0.5)
            guard ChiefLiveCall.shared.session?.isLive == true else { continue }
            await pause(4)
            SimulatorCallProvider.shared.hold(true)
            await pause(20)
            SimulatorCallProvider.shared.hold(false)
            return
        }
        #endif
    }
}
#endif
