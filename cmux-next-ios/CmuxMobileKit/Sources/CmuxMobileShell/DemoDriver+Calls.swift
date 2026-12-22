#if os(iOS) && DEBUG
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
}
#endif
