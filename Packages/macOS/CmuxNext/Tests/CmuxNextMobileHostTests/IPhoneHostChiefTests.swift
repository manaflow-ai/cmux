@testable import CmuxNextAgentPane
import CmuxNextMobile
import Foundation
@testable import CmuxNextMobileHost
import Testing

/// hostd serves phones the app's own Chief (cmux-next-ios full verify D2): a DEV or tagged build keeps its
/// Chief at `~/.cmux/chief/<bundle id>`, so the launch must name that owner instead of letting hostd
/// guess `~/.cmux/chief/default`.
@MainActor
struct IPhoneHostChiefTests {
    static func dependencies(chief: IPhoneHostService.ChiefPlacement?) -> IPhoneHostService.Dependencies {
        IPhoneHostService.Dependencies(
            executable: URL(fileURLWithPath: "/bin/cmux-mobile-host"), baseURL: URL(fileURLWithPath: "/dev/null"),
            stackProjectID: "p", buildSpace: .nightly, stateDirectory: URL(fileURLWithPath: "/tmp/cmux-mobile-state"),
            accessToken: { _ in "t" }, daemonSocket: { "/tmp/cmux-tui-501/cmux-app-tag.sock" }, acpmux: { nil },
            fileRoots: { ["/a"] }, computerName: { "Mac" }, chief: { chief })
    }

    static let account = IPhoneHostService.Account(userID: "u", teamID: "personal-u", teamName: nil, email: nil)

    @Test func theLaunchNamesTheAppsOwnChief() async throws {
        let placement = IPhoneHostService.ChiefPlacement(session: "cmux-chief-1a2b3c4d",
                                                         socket: "/tmp/cmux-tui-501/cmux-chief-1a2b3c4d.sock")
        let dependencies = Self.dependencies(chief: placement)
        let launch = MobileHostLaunch.iPhoneHost(dependencies, executable: URL(fileURLWithPath: "/bin/cmux-mobile-host"),
                                                 account: Self.account, deviceID: "d", deviceName: "Mac",
                                                 daemonSocket: "/tmp/cmux-tui-501/cmux-app-tag.sock",
                                                 chief: await dependencies.chief?())
        let environment = launch.environment(inherited: [:])
        #expect(environment["CMUX_MOBILE_CHIEF_SESSION"] == "cmux-chief-1a2b3c4d")
        #expect(environment["CMUX_MOBILE_CHIEF_SOCKET"] == "/tmp/cmux-tui-501/cmux-chief-1a2b3c4d.sock")
        #expect(environment["CMUX_MOBILE_TEAM_ID"] == "personal-u")
    }

    /// T45: hostd gets the socket of the app's acpmux, which holds the phone records, whatever acpmux the Chief's brain
    /// uses: it marks a phone's Chief lane the phone's only when the owner says it dials that one. Without an acpmux
    /// it gets none, and an inherited value or the old switch never reaches it.
    @Test func hostdGetsTheAppsAcpmuxSocketForTheChiefLane() async throws {
        let inherited = ["CMUX_MOBILE_APP_ACPMUX_SOCKET": "/tmp/other/acpmux.sock", "CMUX_MOBILE_CHIEF_PHONE_LANE": "1"]
        for socket in ["/Users/u/.acpmux/builds/com.cmuxterm.app.debug.tag/acpmux.sock", nil] {
            var dependencies = Self.dependencies(chief: .init(session: "cmux-chief-1a2b3c4d",
                                                              socket: "/tmp/cmux-tui-501/cmux-chief-1a2b3c4d.sock"))
            dependencies.acpmuxEnvironment = socket.map {
                AcpmuxEnvironment(executable: URL(fileURLWithPath: "/usr/bin/true"), home: URL(fileURLWithPath: "/tmp/acpmux-home"),
                                  socketPath: $0, daemonArguments: [], childEnvironment: [:])
            }
            let launch = MobileHostLaunch.iPhoneHost(dependencies, executable: URL(fileURLWithPath: "/bin/cmux-mobile-host"),
                                                     account: Self.account, deviceID: "d", deviceName: "Mac",
                                                     daemonSocket: "/tmp/cmux-tui-501/cmux-app-tag.sock",
                                                     chief: await dependencies.chief?())
            let environment = launch.environment(inherited: inherited)
            #expect(environment["CMUX_MOBILE_APP_ACPMUX_SOCKET"] == socket)
            #expect(environment["CMUX_MOBILE_CHIEF_PHONE_LANE"] == nil)
        }
    }

    @Test func aChiefNotConnectedYetStillNamesItsSession() async throws {
        let dependencies = Self.dependencies(chief: .init(session: "cmux-chief-1a2b3c4d", socket: nil))
        let launch = MobileHostLaunch.iPhoneHost(dependencies, executable: URL(fileURLWithPath: "/bin/cmux-mobile-host"),
                                                 account: Self.account, deviceID: "d", deviceName: "Mac",
                                                 daemonSocket: "/tmp/cmux-tui-501/cmux-app-tag.sock",
                                                 chief: await dependencies.chief?())
        let environment = launch.environment(inherited: [:])
        #expect(environment["CMUX_MOBILE_CHIEF_SESSION"] == "cmux-chief-1a2b3c4d")
        #expect(environment["CMUX_MOBILE_CHIEF_SOCKET"] == nil)
    }
}
