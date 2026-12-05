public import CmuxNextCloud
public import CmuxNextDaemon
import CmuxNextCompat
import Foundation

/// Why a fronted Cloud chat's page is currently unavailable.
public enum CloudFrontedChatUnavailableState: Equatable, Sendable {
    case connecting(machine: String?)
    case resuming(machine: String)
    case paused(machine: String)
    case disconnected(machine: String)
    case chatEnded
    case machineDeleted
    case signedOut
}

/// Observable snapshot of one fronted Cloud machine's reachability and live tabs.
public struct CloudFrontedChatMachineSnapshot: Equatable, Sendable {
    public let listLoaded: Bool
    public let listed: Bool
    public let signedIn: Bool
    public let restoring: Bool
    public let hasSession: Bool
    public let status: CloudMachine.Status?
    public let linkPhase: CloudLinkPhase?
    public let linkEnded: String?
    public let resuming: Bool
    public let connected: Bool
    public let liveTabListRevision: UInt64?
    public let liveTabs: [String: Bool]
    /// The machine's quiet reconnect has failed past the shared bound: its notices say the link is down.
    public let reconnectNotice: Bool

    public init(
        listLoaded: Bool,
        listed: Bool,
        signedIn: Bool,
        restoring: Bool,
        hasSession: Bool,
        status: CloudMachine.Status?,
        linkPhase: CloudLinkPhase?,
        linkEnded: String?,
        resuming: Bool,
        connected: Bool,
        liveTabListRevision: UInt64?,
        liveTabs: [String: Bool],
        reconnectNotice: Bool = false
    ) {
        self.listLoaded = listLoaded
        self.listed = listed
        self.signedIn = signedIn
        self.restoring = restoring
        self.hasSession = hasSession
        self.status = status
        self.linkPhase = linkPhase
        self.linkEnded = linkEnded
        self.resuming = resuming
        self.connected = connected
        self.liveTabListRevision = liveTabListRevision
        self.liveTabs = liveTabs
        self.reconnectNotice = reconnectNotice
    }
}

/// Pure availability classification, notice rendering, and observation helpers for fronted Cloud chats.
@MainActor
public struct CloudFrontedChatAvailability {
    public init() {}
    /// Classifies why a fronted Cloud chat cannot be drawn right now.
    public static func state(
        machineName: String?,
        hasSession: Bool,
        status: CloudMachine.Status?,
        resuming: Bool,
        connected: Bool,
        linkEnded: Bool,
        liveTabMissing: Bool,
        signedIn: Bool,
        restoring: Bool,
        listLoaded: Bool,
        listed: Bool
    ) -> CloudFrontedChatUnavailableState {
        if hasSession {
            let name = machineName ?? "Cloud machine"
            if status == .paused && !resuming { return .paused(machine: name) }
            if resuming || status == .starting { return .resuming(machine: name) }
            if connected { return liveTabMissing ? .chatEnded : .connecting(machine: name) }
            if linkEnded { return .disconnected(machine: name) }
            return .connecting(machine: name)
        }
        if !signedIn && !restoring { return .signedOut }
        if listLoaded && !listed { return .machineDeleted }
        return .connecting(machine: machineName)
    }

    /// Whether a fronted Cloud chat's page may be made now: its machine's link is up and its live tab list loaded and lists
    /// the chat. Before that, the tab's record on that machine is only the last copy this Mac kept (a paused machine keeps it
    /// for hours), with no session: a page made from it was a blank New Tab composer (folder picker, This Mac, plain Mode)
    /// under the chat's title, and as the tab's page it hid the paused machine's Resume notice for good.
    public static func pageReady(connected: Bool, liveTabListLoaded: Bool, chatListed: Bool) -> Bool {
        connected && liveTabListLoaded && chatListed
    }

    /// ``pageReady(connected:liveTabListLoaded:chatListed:)`` of Cloud tab `tab` in its machine's `store`.
    public static func pageReady(connected: Bool, store: DaemonStore, tab: String) -> Bool {
        pageReady(connected: connected, liveTabListLoaded: store.liveTabListRevision != nil, chatListed: store.liveTreeLists(tab: tab) == true)
    }

    /// Builds the notice view for `state`. `sight`: the machine's ended link connects again on its own while a notice of it is
    /// in sight (told here). `refused`: its link was refused for good, the only ended link that offers Reconnect
    /// (`onReconnect`); any other has no button (it reconnects on its own, or its machine is not live).
    public static func notice(
        for state: CloudFrontedChatUnavailableState,
        sight: (@MainActor (Bool) -> Void)? = nil,
        refused: Bool = false,
        onResume: @escaping @MainActor () -> Void,
        onReconnect: @escaping @MainActor () -> Void,
        onNewTab: @escaping @MainActor () -> Void
    ) -> CloudFrontedChatNoticeView {
        let notice = switch state {
        case .connecting(let name):
            CloudFrontedChatNoticeView(message: name.map { "Connecting to \($0)…" } ?? "Connecting to Cloud…")
        case .resuming(let name):
            CloudFrontedChatNoticeView(message: "Resuming \(name)…")
        case .paused(let name):
            CloudFrontedChatNoticeView(message: "\(name) is paused", actionTitle: "Resume", onAction: onResume)
        // retry-prompt-ok: only a link refused for good offers it (`refused`: no new connect changes the refusal); the person
        // clicks once they fixed what refused it. Any other has none: it reconnects on its own, or its machine is not live.
        case .disconnected(let name):
            CloudFrontedChatNoticeView(message: "Couldn't connect to \(name)", actionTitle: refused ? "Reconnect" : nil, onAction: onReconnect)
        case .chatEnded:
            CloudFrontedChatNoticeView(message: "This Cloud chat ended", actionTitle: "New Tab", onAction: onNewTab)
        case .machineDeleted:
            CloudFrontedChatNoticeView(message: "This Cloud machine was deleted", actionTitle: "New Tab", onAction: onNewTab)
        case .signedOut:
            CloudFrontedChatNoticeView(message: "Sign in to cmux Cloud to view this chat", actionTitle: "New Tab", onAction: onNewTab)
        }
        notice.onSight = sight
        return notice
    }

    /// Runs `onReady` once when `revision` becomes non-nil.
    public static func observePrune(
        revision: @escaping @MainActor @Sendable () -> UInt64?,
        onReady: @escaping @MainActor @Sendable () -> Void
    ) -> Task<Void, Never> {
        // task-owner: owned by CloudFrontedChats.pruneObserver; exits after the first non-nil revision
        Task {
            for await current in ObservationStream(revision) where current != nil {
                onReady()
                return
            }
        }
    }

    /// Observes fronted machine snapshots and calls `onChange` whenever any machine's state changes.
    public static func observeMachines(
        snapshot: @escaping @MainActor @Sendable () -> [String: CloudFrontedChatMachineSnapshot],
        onChange: @escaping @MainActor @Sendable ([String: CloudFrontedChatMachineSnapshot], [String: CloudFrontedChatMachineSnapshot]) -> Void
    ) -> Task<Void, Never> {
        // task-owner: owned by CloudFrontedChats.machineObserver; cancelled when replaced
        Task {
            var previous: [String: CloudFrontedChatMachineSnapshot] = [:]
            for await current in ObservationStream(snapshot) where current != previous {
                onChange(previous, current)
                previous = current
            }
        }
    }

    /// Computes which fronted machines changed, which connected cleanly, which fronted tab keys are gone, and which machines need redraws.
    public static func reconcile(
        previous: [String: CloudFrontedChatMachineSnapshot],
        current: [String: CloudFrontedChatMachineSnapshot],
        clearAutoRetry: (String) -> Void,
        dropMissingLiveTabs: (String, [String: Bool]) -> Void,
        dropDeletedSeededTabs: (String) -> Void,
        redrawMachine: (String) -> Void
    ) {
        for (machineID, state) in current where previous[machineID] != state {
            if state.connected, state.liveTabListRevision != nil {
                clearAutoRetry(machineID)
                dropMissingLiveTabs(machineID, state.liveTabs)
            } else if !state.hasSession, state.listLoaded, !state.listed {
                dropDeletedSeededTabs(machineID)
            }
            redrawMachine(machineID)
        }
    }
}
