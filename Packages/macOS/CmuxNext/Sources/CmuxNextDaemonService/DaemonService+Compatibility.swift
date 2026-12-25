public import CmuxNextDaemon

/// Per-machine capability negotiation. `identify` reports each daemon's
/// protocol, build and capabilities; the app turns a feature on only where
/// the machine's daemon reports it, and says "update this machine" where a
/// Cloud machine's own cmux-tui is too old (plans/cmux-next/cloud-ios.md,
/// "Remote daemon compatibility").
extension DaemonService {
    /// What this machine's daemon can do for the app: from the handshake
    /// that refused it while `startup` shows that refusal, else from the
    /// current identity. Nil before the first answer.
    /// Home-only capabilities never count against a remote machine; use
    /// `MachineRegistry.compatibility(of:)` to also drop the ones personal
    /// state moved to the local daemon.
    public var compatibility: DaemonCompatibility? {
        compatibility(notNeeded: isLocal ? DaemonCompatibilityMemo.none : DaemonCompatibilityMemo.remote)
    }

    /// The current (or last) daemon's identity. The store owns it and
    /// replaces it on every handshake, so capabilities follow a daemon that
    /// restarted or was handed off to a newer build after the first connect.
    public var identity: DaemonIdentity? { store.identity }

    /// What a remote daemon need not serve (`MachineRegistry.compatibility(of:)`): one of two sets made once.
    public static func remoteNotNeeded(personalOnHome: Bool) -> Set<String> {
        personalOnHome ? DaemonCompatibilityMemo.remoteWithPersonal : DaemonCompatibilityMemo.remoteReaped
    }

    /// Derived once per daemon identity (each handshake) and `notNeeded`, then answered from the memo
    /// (RFD 0226: a derived value is read from a cache its input's change invalidates, never recomputed per read).
    public func compatibility(notNeeded: Set<String>) -> DaemonCompatibility? {
        if case .unavailable(let error) = startup, let refused = DaemonCompatibility(refusal: error) { return refused }
        guard let identity else { return nil }
        return compatibilityMemo.value(identity, notNeeded: notNeeded)
    }

    /// How many times ``compatibility(notNeeded:)`` derived a value instead of answering from its memo (tests).
    public var compatibilityDerivations: Int { compatibilityMemo.derivations }

    /// The one capability gate's reason for an action that needs
    /// `capability` on this machine (`ActionRegistry.bind(requires:)`, the
    /// sidebar and every handler use it). Never the capability id: before
    /// the daemon answers, it says the service is starting; on a Cloud
    /// machine, update that machine; locally, restart cmux when this tree's
    /// daemon serves the capability (the running one is older), else the
    /// feature is not in this build.
    public func missingCapabilityMessage(_ capability: String) -> String {
        if isLocal, startup.isUnavailable { return RefusalStrings.daemonUnavailable }
        if identity == nil { return isLocal ? RefusalStrings.daemonConnecting : CloudStrings.notConnected }
        return isLocal ? RefusalStrings.needsDaemonCapability(capability) : RefusalStrings.updateCloudMachine
    }

    /// The home daemon may still bring personal state: it has not answered
    /// yet, or it serves `profiles-v1` (its next snapshot carries it).
    public var personalStateMayLoad: Bool {
        !startup.isUnavailable && (identity == nil || supports(DaemonCapability.profiles.rawValue))
    }

    /// Why the home session's personal state (spaces, workspace groups) is
    /// not usable now: still loading on a daemon that serves `profiles-v1`,
    /// else the capability gate's reason.
    public var personalStateUnavailableReason: String {
        let capability = DaemonCapability.profiles.rawValue
        return supports(capability) && !startup.isUnavailable ? RefusalStrings.personalStateLoading : missingCapabilityMessage(capability)
    }

    /// The failures that only an explicit reconnect retries for a link-following service: an
    /// incompatible daemon answers the same until someone updates it.
    nonisolated static func needsExplicitReconnect(_ failure: DaemonError?) -> Bool {
        switch failure {
        case .unsupportedProtocol?, .appTooOld?, .missingCapabilities?: true
        default: false
        }
    }
}

/// The compatibility a daemon last derived, by identity and `notNeeded`. The sidebar asks for every machine on every
/// pass, and deriving it (a capability lookup per required and optional capability) per machine per pass held Leo's
/// NIGHTLY's main thread 76-99 ms at a time (4657674409601, 2026-12-01, 176 machines). A new handshake's identity
/// derives it again; an unchanged one compares field by field, its strings and arrays by storage first.
struct DaemonCompatibilityMemo {
    static let none: Set<String> = []
    static let remote = Set(DaemonCapability.homeOnly)
    static let remoteReaped = remote.union([DaemonCapability.terminalReaperActive.rawValue])
    static let remoteWithPersonal = remoteReaped.union(DaemonCapability.personalOnHome)

    private var identity: DaemonIdentity?
    /// A few sets at most (this Mac's, a remote's, a remote's with personal state on this Mac): no thrash between readers.
    private var entries: [(notNeeded: Set<String>, value: DaemonCompatibility)] = []
    private(set) var derivations = 0

    mutating func value(_ identity: DaemonIdentity, notNeeded: Set<String>) -> DaemonCompatibility {
        if self.identity != identity { self.identity = identity; entries = [] }
        if let hit = entries.first(where: { $0.notNeeded == notNeeded }) { return hit.value }
        derivations += 1
        let value = DaemonCompatibility(identity: identity, notNeeded: notNeeded)
        if entries.count >= 4 { entries.removeFirst() }
        entries.append((notNeeded, value))
        return value
    }
}
