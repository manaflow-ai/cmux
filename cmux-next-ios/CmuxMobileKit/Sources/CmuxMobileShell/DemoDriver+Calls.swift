#if os(iOS) && DEBUG
import CallKit
import CmuxMobileModel
import CmuxMobileVoice
import UIKit

extension DemoDriver {
    /// An agent starts waiting on the person while cmux is in the background: Chief calls, through
    /// the real watch, rules and CallKit. `CMUX_MOBILE_CALL_WAIT` seconds leave time to go Home or lock.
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
        await pause(12)
        UIApplication.shared.endBackgroundTask(background)
    }

    /// The call placed from `call-scope`'s page goes on hold as another phone call would put it:
    /// the system's own hold request, 4 s after it connects, and back 20 s later.
    func callHeld() async {
        await callScope()
        let observer = CXCallObserver()
        let controller = CXCallController(queue: .main)
        for _ in 0..<120 {
            await pause(0.5)
            guard let call = observer.calls.first(where: { $0.hasConnected && !$0.hasEnded }) else { continue }
            await pause(4)
            for held in [true, false] {
                try? await controller.request(CXTransaction(action: CXSetHeldCallAction(call: call.uuid, onHold: held)))
                if held { await pause(20) }
            }
            return
        }
    }
}
#endif
