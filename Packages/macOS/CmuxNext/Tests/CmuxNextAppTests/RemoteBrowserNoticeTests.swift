@testable import CmuxNextApp
import CmuxNextBrowserCore
import CmuxNextDaemonService
import CmuxNextRemoteLocalhostService
import Testing

/// The notice under a browser tab of another machine's workspace says where
/// localhost goes, from the tab's `RemoteLocalhostRoute`.
struct RemoteBrowserNoticeTests {
    @Test func forwardedLocalhostGoesToTheMachine() {
        #expect(RemoteStrings.browserRunsOnThisMac("studio", route: .machine("studio"))
                == "This tab runs on this Mac. localhost goes to studio.")
    }

    @Test func fallbackSaysLocalhostIsThisMacAndWhy() {
        #expect(RemoteStrings.browserRunsOnThisMac("studio", route: .thisMacInstead("studio", .turnedOff))
                == "This tab runs on this Mac, and localhost is this Mac too (forwarding is turned off).")
        #expect(RemoteStrings.browserRunsOnThisMac("studio", route: .thisMacInstead("studio", .updateMachine))
                == "This tab runs on this Mac, and localhost is this Mac too (studio needs a cmux update).")
        #expect(RemoteStrings.browserRunsOnThisMac("studio", route: .thisMacInstead("studio", .webKit))
                == "This tab runs on this Mac, and localhost is this Mac too (WebKit tabs cannot forward localhost).")
    }

    /// A Cloud machine never forwards its localhost over its link: an update must not be the advice.
    @Test @MainActor func aCloudMachinesTabNamesNoUpdate() {
        let service = RemoteLocalhostService(machines: MachineRegistry(local: DaemonService()), environment: [:])
        let cloud = DaemonService(machineID: "cloud:fixture"), ssh = DaemonService(machineID: "ssh-fixture")
        let route = service.route(daemon: cloud, workspace: nil, engine: .cef)
        guard case .thisMacInstead(_, .cloudMachine) = route else { Issue.record("\(route)"); return }
        #expect(RemoteStrings.browserRunsOnThisMac("studio", route: .thisMacInstead("studio", .cloudMachine))
                == "This tab runs on this Mac, and localhost is this Mac too (this tab can’t open studio’s own localhost yet).")
        // An older machine of another kind does need the update.
        guard case .thisMacInstead(_, .updateMachine) = service.route(daemon: ssh, workspace: nil, engine: .cef) else {
            Issue.record("the SSH machine's route changed"); return
        }
    }

    @Test func noRouteKeepsTheOldText() {
        #expect(RemoteStrings.browserRunsOnThisMac("studio", route: nil) == "This tab runs on this Mac, not on studio.")
        #expect(RemoteStrings.browserRunsOnThisMac("studio", route: .thisMac) == "This tab runs on this Mac, not on studio.")
    }
}
