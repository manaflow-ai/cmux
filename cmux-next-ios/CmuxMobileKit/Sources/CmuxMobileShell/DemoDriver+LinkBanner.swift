#if os(iOS) && DEBUG
import CmuxMobileDesign
import CmuxMobileLive
import CmuxMobileTransport
import Foundation

/// `-cmux-mobile-demo link-*`: the Workspaces banner through a link's phases on the mock Mac, each
/// phase put through the live coordinator's own rule (``LiveCoordinator/bannerStep``) on the demo's
/// clock, so a capture shows what a person sees at each second:
/// - `link-cold-launch`: the first dial links in 2 s. Nothing shows.
/// - `link-blip`: a linked Mac drops for 3 s and comes back. Nothing shows.
/// - `link-outage`: it drops for 15 s: "Reconnecting…" from 10 s, gone when the link is back.
/// - `link-first-dial-slow`: a first dial that has never connected outlasts the bound: "Connecting…".
/// - `link-mac-offline`: the Mac's presence says offline: "Offline" at once, as before.
extension DemoDriver {
    nonisolated static let linkBannerNames: Set<String> = [
        "link-cold-launch", "link-blip", "link-outage", "link-first-dial-slow", "link-mac-offline",
    ]

    func linkBanner(_ name: String) async {
        shell.tab = .workspaces
        let mac = shell.store.activeTeam?.macs.first
        let demo = LinkBannerDemo(shell: shell, macName: mac?.name ?? "Mac Studio", macID: mac?.id ?? "mac-studio")
        switch name {
        case "link-cold-launch":
            await demo.run([(.connecting(.wireGuard, attempt: 1), 0), (.connected(.wireGuard, .direct, rttMillis: 12), 2)],
                           everConnected: false)
        case "link-blip":
            await demo.run([(.connecting(.wireGuard, attempt: 1), 0), (.connected(.wireGuard, .direct, rttMillis: 12), 3)],
                           everConnected: true)
        case "link-outage":
            await demo.run([(.connecting(.wireGuard, attempt: 1), 0),
                            (.waiting(.wireGuard, attempt: 2, reason: "timeout", retryIn: .seconds(2)), 4),
                            (.connecting(.wireGuard, attempt: 3), 6),
                            (.connected(.wireGuard, .direct, rttMillis: 12), 15)],
                           everConnected: true)
        case "link-first-dial-slow":
            await demo.run([(.connecting(.wireGuard, attempt: 1), 0)], everConnected: false)
        case "link-mac-offline":
            await demo.run([(.macOffline, 0)], everConnected: true)
        default:
            break
        }
    }
}

/// Runs a link's phases through the coordinator's banner rule, as `phaseChanged` does.
@MainActor
private struct LinkBannerDemo {
    let shell: ShellModel
    let macName: String
    let macID: String

    /// Each phase at its second from the drop (the first entry is the drop itself).
    func run(_ phases: [(LinkMachine.Phase, Double)], everConnected: Bool) async {
        shell.linkBannerDemo = (true, nil)
        let start = ContinuousClock.now
        var pending: Task<Void, Never>?
        for (phase, at) in phases {
            let wait = start + .seconds(at) - ContinuousClock.now
            if wait > .zero { try? await Task.sleep(for: wait) } // demo: paces the recording
            pending?.cancel()
            let down = phase.isConnected ? .zero : ContinuousClock.now - start
            let step = LiveCoordinator.bannerStep(
                for: phase, macName: macName, macID: macID, everConnected: everConnected, wasConnected: everConnected,
                relayAvailable: true, current: shell.linkBannerDemo.state, down: down)
            switch step {
            case .show(let state):
                shell.linkBannerDemo.state = state
            case .after(let delay, let state):
                pending = Task { @MainActor [shell] in
                    try? await Task.sleep(for: delay) // demo: the coordinator's own quiet bound
                    guard !Task.isCancelled else { return }
                    shell.linkBannerDemo.state = state
                }
            }
        }
    }
}
#endif
