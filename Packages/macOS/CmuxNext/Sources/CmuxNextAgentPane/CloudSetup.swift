import Foundation
import os

/// Cloud first use (cmux-tui/docs/model-connections.md, "Cloud first use"): which model connection
/// serves each family for Cloud chats (`cloud.setup.state`), opening Settings > Cloud > Cloud models
/// (`cloud.connect`), and running one-click or Settings setup while waiting for a connection to
/// appear (`cloud.setUp`).
///
/// What it reads and how it connects are seams the App fills (``read``, ``openConnectionSettings``,
/// ``connectInPlace``). Every change to connections calls ``connectionsChanged()``.
@MainActor
public final class CloudSetup {
    /// One connection as `_acpmux/connections` lists it (`Connection`), in daemon order.
    public nonisolated struct Connection: Sendable, Equatable {
        public var id: String
        public var families: [String]
        public var signedIn: Bool
        public var enabled: Bool
        public var servesCloud: Bool
        public var canServeCloud: Bool
        public var endpointProfile: Bool
        public var endpointCredentials: Bool
        public var launchHarness: String?
        public var subscriptionCredentials: Bool
        public var kind: String?

        public init(id: String, families: [String], signedIn: Bool = true, enabled: Bool = true, servesCloud: Bool = true,
                    canServeCloud: Bool? = nil, endpointProfile: Bool = false, endpointCredentials: Bool = false,
                    launchHarness: String? = nil, subscriptionCredentials: Bool = false, kind: String? = nil) {
            (self.id, self.families, self.signedIn, self.enabled, self.servesCloud) = (id, families, signedIn, enabled, servesCloud)
            self.canServeCloud = canServeCloud ?? servesCloud
            (self.endpointProfile, self.endpointCredentials) = (endpointProfile, endpointCredentials)
            self.launchHarness = launchHarness
            self.subscriptionCredentials = subscriptionCredentials
            self.kind = kind
        }

        /// A `Connection` object of `_acpmux/connections`; nil for anything without an id.
        public init?(json: [String: Any]) {
            guard let id = json["id"] as? String, !id.isEmpty else { return nil }
            let endpoint = json["kind"] as? String == "endpoint"
            self.init(id: id, families: json["cloud_families"] as? [String] ?? json["families"] as? [String] ?? [],
                      signedIn: json["signed_in"] as? Bool ?? true, enabled: json["enabled"] as? Bool ?? true,
                      servesCloud: json["serves_cloud"] as? Bool ?? true,
                      canServeCloud: json["can_serve_cloud"] as? Bool,
                      endpointProfile: endpoint,
                      endpointCredentials: json["endpoint_credentials"] as? Bool == true,
                      launchHarness: json["launch_harness"] as? String,
                      subscriptionCredentials: ["grok-plan", "copilot-plan", "kimi-plan"].contains(json["kind"] as? String ?? ""),
                      kind: json["kind"] as? String)
        }
    }

    /// Why a family with a known readiness answer has no usable Cloud connection.
    public nonisolated enum ConnectionReason: String, Sendable {
        case none, signedOut, off, cloudOff
    }

    /// Picker readiness, including reasons only for families known to be disconnected.
    public nonisolated struct Readiness: Sendable {
        public var families: [String: Bool]
        public var reasons: [String: ConnectionReason]
        public var servedHarnesses: [String]
        public var pendingHarnesses: [String]
        public var unavailableEndpointHarnesses: [String]

        public init(families: [String: Bool] = [:], reasons: [String: ConnectionReason] = [:],
                    servedHarnesses: [String] = [], pendingHarnesses: [String] = [],
                    unavailableEndpointHarnesses: [String] = []) {
            (self.families, self.reasons) = (families, reasons)
            (self.servedHarnesses, self.pendingHarnesses, self.unavailableEndpointHarnesses) = (servedHarnesses, pendingHarnesses, unavailableEndpointHarnesses)
        }
    }

    /// What serves Cloud now. `personal` nil: this Mac's connections could not be read;
    /// `organization` nil: the team's shared keys could not be read.
    public nonisolated struct Snapshot: Sendable, Equatable {
        public var personal: [Connection]?
        /// The families the organization serves: the agents of its shared keys that are set.
        public var organization: Set<String>?

        public init(personal: [Connection]?, organization: Set<String>?) {
            (self.personal, self.organization) = (personal, organization)
        }

        /// The organization's families from its shared keys (`team.agent_key.status` rows).
        public static func organization(keys: [(agent: String, set: Bool)]) -> Set<String> {
            Set(keys.filter(\.set).map(\.agent))
        }

        /// Whether a connection serves `family`; nil when this Mac's connections were not read and
        /// no organization key serves it.
        public func serves(_ family: String) -> Bool? {
            if let personal, personal.contains(where: { $0.enabled && $0.signedIn && $0.servesCloud && $0.families.contains(family) }) {
                return true
            }
            if organization?.contains(family) == true { return true }
            return personal == nil ? nil : false
        }

        fileprivate func connectionReason(for family: String) -> ConnectionReason {
            let matching = personal?.filter { $0.families.contains(family) } ?? []
            if matching.contains(where: { $0.canServeCloud && !$0.servesCloud && $0.enabled && $0.signedIn }) { return .cloudOff }
            if matching.contains(where: { $0.servesCloud && $0.enabled && !$0.signedIn }) { return .signedOut }
            if matching.contains(where: { $0.servesCloud && !$0.enabled }) { return .off }
            return .none
        }
    }

    /// The families a Cloud chat runs.
    public nonisolated static let families = ["claude", "codex"]

    private nonisolated static let nativeHarnesses = ["antigravity", "gemini", "grok"]

    public nonisolated static let setupFamilies = families + nativeHarnesses

    /// The setup actions accepted by `cloud.setUp`. Each opens its family in Settings > Cloud > Cloud models
    /// or runs the one-click sign-in flow when supported.
    public nonisolated enum Action: String, Sendable, CaseIterable {
        case connectChatGPT, setUpClaude, addKey, openSettings

        /// Legacy row identifiers understood by existing Settings links.
        public var settingsRow: String? {
            switch self {
            case .connectChatGPT: "cloud.chatgpt"
            case .setUpClaude: "cloud.claude"
            case .addKey: "cloud.apiKey"
            case .openSettings: nil
            }
        }
    }

    /// Whether `value` can name a connection (an `_acpmux/connections` id, family, or environment id).
    public nonisolated static func isConnectionID(_ value: String) -> Bool {
        (1...128).contains(value.utf8.count) && value.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A) || ".-_:@".utf8.contains(byte)
        }
    }

    /// Cloud setup also accepts named harness profiles such as `providers/deepseek`.
    public nonisolated static func isSetupFamily(_ value: String) -> Bool {
        (1...128).contains(value.utf8.count)
            && value.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { isConnectionID(String($0)) }
    }

    public nonisolated struct SetupCompletion: Sendable, Equatable {
        public let machine: String?
        public let environment: String?

        public init(machine: String? = nil, environment: String? = nil) {
            self.machine = machine
            self.environment = environment
        }
    }

    /// Why a setup wait ended without a connection: withdrawn (cancelled or account changed), or the
    /// in-place sign-in it started failed with acpmux's code.
    public nonisolated enum SetUpEnd: Error, Equatable, Sendable { case withdrawn, failed(String) }

    /// Reads what serves Cloud now.
    public var read: (@MainActor () async -> Snapshot)?
    /// Test seam overriding the Settings / one-click setup action.
    public var run: (@MainActor (Action, String, String?) async -> Void)?
    /// Starts an unscoped connection from the setup card. False falls back to opening Settings.
    public var connectInPlace: (@MainActor (Action) async -> Bool)?
    /// Opens Settings > Cloud > Cloud models for the selected family.
    public var openConnectionSettings: (@MainActor (String, String?, Bool, String?, String?) -> Void)?
    /// Current Cloud account scope; a change withdraws in-flight waits.
    public var accountScope: (@MainActor () -> [String?])?

    /// One wait's wake: fired once, by a change or by its task's cancel, whichever comes first.
    private nonisolated final class Wake: Sendable {
        private let state = OSAllocatedUnfairLock<(continuation: CheckedContinuation<Void, Never>?, fired: Bool)>(initialState: (nil, false))

        func hold(_ continuation: CheckedContinuation<Void, Never>) {
            let now = state.withLock { state in
                if state.fired { return true }
                state.continuation = continuation
                return false
            }
            if now { continuation.resume() }
        }

        func fire() {
            let continuation = state.withLock { state in
                state.fired = true
                defer { state.continuation = nil }
                return state.continuation
            }
            continuation?.resume()
        }
    }

    private var waiters: [UUID: Wake] = [:]
    private var changes = 0
    private var failures: [String: (count: Int, code: String)] = [:]

    public init(read: (@MainActor () async -> Snapshot)? = nil, run: (@MainActor (Action, String, String?) async -> Void)? = nil) {
        (self.read, self.run) = (read, run)
    }

    /// Per family a Cloud chat runs, whether a connection serves it now (`cloud.setup.state`).
    public func served(machine: String? = nil, environment: String? = nil) async -> Readiness {
        guard let read else { return Readiness() }
        let snapshot = await read()
        return (Self.families + Self.nativeHarnesses).reduce(into: Readiness()) { state, family in
            guard let serves = snapshot.serves(family), serves || snapshot.organization != nil else { return }
            state.families[family] = serves
            if !serves { state.reasons[family] = snapshot.connectionReason(for: family) }
        }
    }

    /// The picker's Connect shows the family's Settings destination (`cloud.connect`).
    public func connect(family: String, machine: String? = nil, environment: String? = nil, recoverySession: String? = nil) {
        openConnectionSettings?(family, machine, false, environment, recoverySession)
    }

    /// The connections changed: every wait checks again.
    public func connectionsChanged() {
        changes += 1
        let woken = waiters
        waiters = [:]
        for wake in woken.values { wake.fire() }
    }

    /// The `family` sign-in started in place ended without a connection; waits for that family stop.
    public func signInFailed(_ code: String, family: String) {
        failures[family] = ((failures[family]?.count ?? 0) + 1, code)
        connectionsChanged()
    }

    /// Waits until a connection serves `family`, checking at each ``connectionsChanged()``.
    public func waitUntilServed(family: String) async -> Bool {
        await waitUntilServed(family: family, account: accountScope?(), failuresSeen: nil)
    }

    private func waitUntilServed(family: String, account: [String?]?, failuresSeen: Int?) async -> Bool {
        guard let read, !Task.isCancelled, account == accountScope?() else { return false }
        let seen = changes
        if await read().serves(family) == true { return true }
        if let failuresSeen, (failures[family]?.count ?? 0) != failuresSeen { return false }
        if changes == seen { await nextChange() }
        return await waitUntilServed(family: family, account: account, failuresSeen: failuresSeen)
    }

    private func nextChange() async {
        let id = UUID(), wake = Wake()
        waiters[id] = wake
        await withTaskCancellationHandler {
            await withCheckedContinuation { wake.hold($0) }
        } onCancel: {
            wake.fire()
        }
        waiters[id] = nil
    }

    /// Runs `action` and waits for a connection serving `family`, reporting why it ended without one.
    public func setUpResult(_ action: Action, family: String, machine: String? = nil, environment: String? = nil) async -> Result<SetupCompletion, SetUpEnd> {
        let account = accountScope?()
        guard !Task.isCancelled else { return .failure(.withdrawn) }
        var failuresSeen: Int?
        if let run {
            await run(action, family, machine)
        } else {
            let unscoped = machine == nil && environment == nil
            let oneClick = (action == .setUpClaude && family == "claude") || (action == .connectChatGPT && family == "codex")
            let before = failures[family]?.count ?? 0
            let started = unscoped && oneClick ? await connectInPlace?(action) == true : false
            if started { failuresSeen = before }
            guard !Task.isCancelled, account == accountScope?() else { return .failure(.withdrawn) }
            if !started { openConnectionSettings?(family, machine, true, environment, nil) }
        }
        connectionsChanged()
        guard await waitUntilServed(family: family, account: account, failuresSeen: failuresSeen),
              !Task.isCancelled, account == accountScope?() else {
            guard !Task.isCancelled, let failuresSeen, let failed = failures[family], failed.count != failuresSeen else {
                return .failure(.withdrawn)
            }
            return .failure(.failed(failed.code))
        }
        return .success(SetupCompletion(machine: machine, environment: environment))
    }
}
