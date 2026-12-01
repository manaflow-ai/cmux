import CmuxNextAgentPane
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextHostedChief
import CmuxNextMobileHost
import CmuxNextPages
import CmuxNextRemote
import CmuxNextServer
import Foundation

extension ServerReachService {
    /// The App's service: dials paired servers with the bundled cmux-tui.
    static func app(services: AppServices) -> ServerReachService {
        let feed = services.feed
        let binary = try? DaemonLauncher.resolveBinary(bundle: .main, environment: ProcessInfo.processInfo.environment)
        let bundled: URL? = services.bundledCLI.candidate
        let cli = bundled.flatMap { FileManager.default.isExecutableFile(atPath: $0.path) ? $0 : nil }
        return ServerReachService(
            machines: services.machines,
            mainWork: services.mainWork,
            call: { [weak feed] path, body in
                guard let feed else { throw FeedServiceError.signedOut }
                return try await feed.call(path, body)
            },
            signedInUser: { nil },
            paths: SSHPaths.standard(bundleID: services.environment.launch.bundleID),
            binary: binary,
            local: { ServerReachService.thisMac() },
            linkPeers: { await ServerReachService.readLinkPeers(binary: cli) },
            cli: cli,
            linkSetupFile: cli.map { _ in
                var environment = ProcessInfo.processInfo.environment
                if let stateDirectory = services.environment.daemonStateDirectory {
                    environment["CMUX_TUI_STATE_DIR"] = stateDirectory.path
                }
                return ServerReachPlan.defaultLinkSetupFile(environment: environment, home: NSHomeDirectory())
            })
    }
}

extension ServerMenuBarController {
    /// The App's menu bar item: this Mac's server status.
    static func app(services: AppServices) -> ServerMenuBarController {
        ServerMenuBarController(makeSource: { nil },
                                makeAddServer: { [person = PersonInputCheck(sources: services.personInput.sources)] in AddServerDialog(model: $0, isPersonEvent: person.isPerson) },
                                makeInvite: { nil },
                                qr: { [qrCode = PairingQRCode()] in qrCode.pngDataURL(for: $0) })
    }
}
