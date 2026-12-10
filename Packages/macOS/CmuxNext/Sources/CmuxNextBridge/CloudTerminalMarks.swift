public import CmuxNextDaemon
public import Observation

/// The terminals of this Mac that are a Cloud v2 machine's shell: the chat's Terminal opens one beside it
/// (`tab.open {kind: "terminal", machine}`, ``AgentPaneOpenTab/cloudTerminal``), a tab of this Mac's daemon whose
/// command reaches the machine. Its strip tab wears the cloud, as a Cloud machine's own terminal does
/// (`TabItem.setMachineBadge`), which a tab of this Mac never drew. Kept by the terminal's surface, in memory: a
/// terminal restarted after a relaunch is a plain shell of this Mac again. It also remembers which chat opened each
/// machine terminal and machine browser, so a new terminal or browser from one of them goes to that chat's machine.
@MainActor
@Observable
public final class CloudTerminalMarks {
    /// The chat a machine terminal or machine browser was opened from, as (machine, tab id) of the chat's tab here.
    public typealias Chat = (machine: String, key: String)

    private var surfaces: Set<SurfaceID> = []
    @ObservationIgnored private var terminalChats: [SurfaceID: Chat] = [:]
    @ObservationIgnored private var browserChats: [String: Chat] = [:]
    @ObservationIgnored private var rehydrationSurfaces: Set<SurfaceID> = []
    @ObservationIgnored private var rehydrations: [SurfaceID: Task<Void, Never>] = [:]

    public init() {}

    /// The terminal on `surface` is a Cloud machine's shell, opened from `chat` (nil: not known).
    public func mark(_ surface: SurfaceID, chat: Chat? = nil) {
        if !surfaces.contains(surface) { surfaces.insert(surface) } // a mark already there wakes no strip item
        if let chat { terminalChats[surface] = chat }
    }

    /// Restores the Cloud identity of a terminal that survived an app relaunch. The process info is the daemon's
    /// source of truth for terminals opened by the Cloud v2 bridge, while a missing or ordinary shell response stays
    /// a plain terminal.
    public func rehydrate(_ surface: SurfaceID, from process: TerminalProcessInfoRequest.Response?) {
        guard process?.isCloudMachineTerminal == true else { return }
        mark(surface)
    }

    /// Reads a local terminal's process identity once. The response is asynchronous because the daemon owns the PTY
    /// process, while the mark remains on this main-actor store for strip observation.
    public func rehydrate(_ surface: SurfaceID, using connection: DaemonConnection?) {
        guard !isMarked(surface), !rehydrationSurfaces.contains(surface), let connection else { return }
        rehydrationSurfaces.insert(surface)
        rehydrations[surface] = Task { [weak self] in
            let process = await connection.readProcessInfo(surface, timeout: .seconds(1))
            guard let self else { return }
            self.rehydrate(surface, from: process)
            self.rehydrations.removeValue(forKey: surface)
        }
    }

    /// Whether the terminal on `surface` wears the cloud.
    public func isMarked(_ surface: SurfaceID) -> Bool { surfaces.contains(surface) }

    /// The browser tabs bound to proxy machine `machine` (`RemoteLocalhostService.proxyMachinePrefix` + id) were
    /// opened from `chat`.
    public func noteBrowser(machine: String, chat: Chat) { browserChats[machine] = chat }

    /// The Cloud v2 chat a tab belongs to: the chat whose Terminal opened the terminal on `surface`, else the chat
    /// whose Browser opened the tab bound to proxy machine `browserMachine`. A new terminal or browser from such a
    /// tab opens on the same chat's machine, as from the chat itself (``AgentPaneView/openCloudTool``).
    public func chat(surface: SurfaceID?, browserMachine: String?) -> Chat? {
        surface.flatMap { terminalChats[$0] } ?? browserMachine.flatMap { browserChats[$0] }
    }

    /// `then`, after marking the new terminal when `cloud` (the request names a machine,
    /// `AgentPaneOpenTab.cloudTerminal`) as opened from `chat`; `then` itself otherwise.
    public func marking(_ cloud: Bool, chat: Chat? = nil, then: @escaping @MainActor (SurfaceID) -> Void) -> @MainActor (SurfaceID) -> Void {
        guard cloud else { return then }
        return { [weak self] surface in
            self?.mark(surface, chat: chat)
            then(surface)
        }
    }
}
