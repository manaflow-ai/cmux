#if os(iOS)
import CmuxMobileAgentChat
import CmuxMobileAuth
import CmuxMobileDesign
import CmuxMobileModel
import CmuxMobileSandbox
import CmuxMobileWorkspaces
import Foundation
import SwiftUI

/// Linux on this iPhone (the `onboarding.ondeviceLinux` experiment), shown the way a Mac's workspace is: the
/// app's own workspace page, with a terminal tab on the guest's console and an agent chat whose commands run
/// in the guest. It has a store of its own (one device, "This iPhone", one workspace), so nothing of it mixes
/// into the account's Macs and their live data.
@MainActor
final class OnDeviceLinuxSpace {
    static let shared = OnDeviceLinuxSpace()

    static let workspaceID = "ondevice-linux-ws"
    static let terminalTabID = "ondevice-linux-sh"
    static let agentTabID = "ondevice-linux-agent"

    let store: AppStore
    let terminal: GhosttyTerminalTabContent
    /// The model the agent calls, as the account signed in now.
    var model: LinuxAgentModel?

    private init() {
        let device = MacDevice(id: OnDeviceLinuxLauncher.deviceID, name: String(localized: "This iPhone"), isOnline: true)
        let team = Team(id: "ondevice-linux-team", name: String(localized: "This iPhone"), macs: [device])
        let workspace = Workspace(
            id: Self.workspaceID, macID: device.id, title: String(localized: "Linux"), directory: "/root",
            tabs: [
                WorkspaceTab(id: Self.terminalTabID, kind: .terminal, title: "sh", subtitle: "/root"),
                // No harness: the chat names it "Agent", never an agent the phone does not run.
                WorkspaceTab(id: Self.agentTabID, kind: .agent, title: String(localized: "Agent"),
                             subtitle: String(localized: "Agent"), harness: ""),
            ],
            lastActivityAt: Date(), colorHex: "#30D158", icon: "terminal", activeTabID: Self.terminalTabID
        )
        store = AppStore(teams: [team], activeTeamID: team.id, workspaces: [workspace], feed: [], tabMemory: .inMemory())
        store.tracksMacData = false
        store.teamDataState = .loaded

        terminal = GhosttyTerminalTabContent()
        terminal.sessionProvider = { tab, _ in tab.id == Self.terminalTabID ? LinuxTerminalSession() : nil }
        terminal.hasLiveSession = { _, _ in true }
        terminal.macName = { _ in String(localized: "This iPhone") }
        // The failed page's Retry boots the machine again.
        terminal.reconnect = { _ in LinuxMachine.shared.restart() }

        AgentSessionDirectory.shared.deviceSources[OnDeviceLinuxLauncher.deviceID] = { [weak self] summary in
            guard let model = self?.model else {
                return DisconnectedAgentSource(summary: summary)
            }
            return LinuxAgentSource(summary: summary, model: model)
        }
    }

    /// The agent's model as `auth`'s account: cmux Cloud's router at this build's Cloud address, in the
    /// account's personal team first, then each of its teams.
    func configure(auth: CmuxMobileAuthModel, teams: [String]) {
        #if DEBUG
        let debug = true
        #else
        let debug = false
        #endif
        let base = CloudBackendOverride.cloudService(
            environment: ProcessInfo.processInfo.environment,
            infoValue: Bundle.main.object(forInfoDictionaryKey: "CmuxMobileCloudAPIBase") as? String,
            defaults: .standard, debug: debug
        )?.url
        let buildSpace = auth.buildSpace
        model = LinuxAgentModel(
            baseURL: base,
            accessToken: { [weak auth] force in
                guard let auth else { throw LinuxAgentModel.Failure("signed out") }
                return try await auth.serviceAccessToken(forceRefresh: force)
            },
            teams: [nil] + teams.map(Optional.some),
            prepare: { request in try buildSpace.apply(to: &request) }
        )
        #if DEBUG
        // A UI test's stand-in router: scripted words, real commands in the guest (LinuxAgentRehearsal).
        if LinuxAgentRehearsal.isRequested {
            model?.baseURL = base ?? URL(string: "https://rehearsal.invalid")
            model?.session = LinuxAgentRehearsal.session()
            model?.accessToken = { _ in "rehearsal" }
        }
        #endif
    }
}

/// The full-screen page: the workspace, and a Done that leaves it (the machine keeps running).
struct OnDeviceLinuxScreen: View {
    let auth: CmuxMobileAuthModel
    let accountStore: AppStore
    @Environment(\.dismiss) private var dismiss
    private let space = OnDeviceLinuxSpace.shared

    var body: some View {
        NavigationStack {
            WorkspaceScreen(store: space.store, workspaceID: OnDeviceLinuxSpace.workspaceID, terminal: space.terminal)
                .navigationBarOwned(.visible)
        }
        .environment(space.store)
        .onAppear {
            space.configure(auth: auth, teams: accountStore.teams.map(\.id).filter { !$0.isEmpty })
            // Opening the page again retries a failed boot.
            if case .failed = LinuxMachine.shared.phase { LinuxMachine.shared.restart() } else { LinuxMachine.shared.start() }
        }
        .accessibilityIdentifier("ondevice-linux.screen")
    }
}
#endif
