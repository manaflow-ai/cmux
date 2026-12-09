import CmuxNextDesign
import CmuxNextPages
import CmuxNextRemoteLocalhostService
import Foundation

// A remote program's BROWSER (Remote Spaces S10, HostURLOpens): one-line forwards to the App's owners. Only a cmux
// browser tab beside the sender's terminal opens it (another browser of this Mac would reach this Mac's loopback).
extension AppServices: HostURLOpenHost {
    func open(url: URL, machineID: String, fromTerminal terminal: String, tab: String) -> Bool { LinkRouter.shared.routing().browserEnabled && LinkRouter.shared.openTerminalLink(url, terminal: terminal, source: tab, explicit: true, background: true) == .cmuxBrowser }
    func attendedSecondsAgo(machineID: String, tab: String) -> Double? { notifications.typedAgo(tabID: tab, onMachine: machineID) }
    func holdHostOpen(_ message: String, open: @escaping @MainActor () -> Void) { CmuxToastCenter.shared.showAction(message, title: HostURLOpenStrings.open, id: "hostURLOpen", in: windows.active?.window, duration: .seconds(20), cause: .background, action: open) }
    func refuseHostOpen(_ message: String) { CmuxToastCenter.shared.showNotice(message, id: "hostURLOpen", in: windows.active?.window, cause: .person, duration: .seconds(12)) }
}
