public import CmuxNextDaemon
public import Foundation

/// The record's rules, each one call into cmux-cloud-machine (`rules.rs`, `cap.rs`, `limits.rs`);
/// the names are the ones the app has always called.
extension CloudMachine {
    /// Whether the machine has run at least once (a paused machine ran before it paused).
    public var hasRun: Bool { facts.hasRun }

    /// The machine is gone or going: not listed to phones.
    public var isGoneForPhones: Bool { facts.goneForPhones }

    /// This list read's record taken over `current`, the session's copy (`CloudMachineSession.listed`):
    /// a connect since the read began keeps `current`'s live status.
    public func listed(over current: CloudMachine, connectedSinceRead: Bool) -> CloudMachine {
        struct Request: Encodable { var record: CloudMachine, current: CloudMachine, connectedSinceRead: Bool }
        struct Reply: Decodable { var machine: CloudMachine }
        let request = Request(record: self, current: current, connectedSinceRead: connectedSinceRead)
        var listed = CloudMachineRules().call("cloud_machine_listed", request, as: Reply.self)?.machine ?? self
        listed.environmentId = environmentId ?? current.environmentId
        return listed
    }

    /// What a session does when this record replaces one whose status was `previous`.
    public enum RecordEdge: String, Equatable, Sendable, Decodable { case suspend, connect, retry }

    /// This record's ``RecordEdge`` over `previous`; nil: nothing to do.
    public func edge(from previous: Status, wasResuming: Bool, connected: Bool) -> RecordEdge? {
        struct Request: Encodable { var record: CloudMachine, previous: Status, wasResuming: Bool, connected: Bool }
        struct Reply: Decodable { var edge: RecordEdge? }
        let request = Request(record: self, previous: previous, wasResuming: wasResuming, connected: connected)
        return CloudMachineRules().call("cloud_machine_edge", request, as: Reply.self)?.edge ?? nil
    }

    /// How long a session waits before it dials this machine again by itself after its `attempt`th refusal in a row as
    /// not up yet (0 for the first; `CloudMachineSession.showEnded`); nil: it waits for the person's Connect.
    public func redialAfterNotUp(attempt: Int) -> Duration? {
        struct Request: Encodable { var status: Status, attempt: Int }
        struct Reply: Decodable { var afterMs: Int? }
        let reply = CloudMachineRules().call("cloud_machine_redial_after_not_up", Request(status: status, attempt: attempt), as: Reply.self)
        return reply?.afterMs.map { .milliseconds($0) }
    }

    /// Whether a pending change holds back a connect from `origin` (`CloudMachineSession.connect`).
    public func holdsConnect(origin: CloudLinkOrigin, appLink: Bool) -> Bool {
        struct Request: Encodable { var machine: CloudMachine, origin: String, appLink: Bool }
        struct Reply: Decodable { var holds: Bool }
        let request = Request(machine: self, origin: origin.rawValue, appLink: appLink)
        return CloudMachineRules().call("cloud_machine_holds_connect", request, as: Reply.self)?.holds ?? shownStatus.isChanging
    }

    /// The machine's status as the person sees it: the API record, except that a connected daemon is a running
    /// machine. A create response has no status (decoded as provisioning) and the list is not polled, so the record
    /// alone said "provisioning" after the terminal worked.
    public func effectiveStatus(daemonConnected: Bool) -> Status {
        (shownStatus == .provisioning || shownStatus == .unknown) && daemonConnected ? .running : shownStatus
    }

    /// What a person's resume that waits to dial does with this record (`CloudMachineSession.attach`, cmux#66354):
    /// dial on the first record that reads the machine started, not on the start's answer; keep waiting while the
    /// platform still reads it paused.
    public func resumeDial(waiting: Bool) -> (dial: Bool, waiting: Bool) {
        struct Request: Encodable { var machine: CloudMachine, waiting: Bool }
        struct Reply: Decodable { var dial: Bool, waiting: Bool }
        let reply = CloudMachineRules().call("cloud_machine_resume_dial", Request(machine: self, waiting: waiting), as: Reply.self)
        return reply.map { ($0.dial, $0.waiting) } ?? (false, false)
    }

    /// The harnesses whose credentials `identity`'s daemon takes at a chat's start (`CloudMachineSession`): none
    /// unless it serves credentials; a subscription's every harness, else only those that need no subscription.
    public nonisolated static func confirmedCredentialHarnesses(identity: DaemonIdentity?, subscription: Bool) -> Set<String>? {
        let capability = AgentSessionAttachClient.credentialsCapability(harness: nil, nativeKey: true, subscription: subscription)
        guard let identity, identity.supports(capability) else { return nil }
        let prefix = "agent-session-start-endpoint-harness:"
        return Set(identity.capabilities.compactMap { value in
            guard value.hasPrefix(prefix) else { return nil }
            let harness = String(value.dropFirst(prefix.count))
            return subscription || ["gemini", "grok", "antigravity", "opencode"].contains(harness) ? harness : nil
        })
    }

    /// This machine's entry in `cmux link start-chat plan`'s `machines`.
    public func startChatPlanEntry(connected: Bool, chats: Int?) -> [String: Any] {
        struct Request: Encodable { var machine: CloudMachine, connected: Bool, chats: Int? }
        struct Reply: Decodable { var entry: JSONValue }
        let reply = CloudMachineRules().call("cloud_machine_plan_entry", Request(machine: self, connected: connected, chats: chats), as: Reply.self)
        let data = reply.flatMap { try? JSONEncoder().encode($0.entry) }
        var entry = data.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
            ?? ["id": id, "title": title, "status": shownStatus.rawValue, "connected": connected]
        entry["environment"] = environmentId
        return entry
    }

    /// The name a new machine gets when the person typed none: the chat's repo or folder name when it is made for
    /// a chat in `folder` ("cmux", then "cmux 2"; cmux-cloud-machine `rules::default_name_for`), else `base` when
    /// no title in `taken` is it, else the first free `numbered(n)` from 2. Leo, 2026-12-03, on a move chip
    /// that said "Cloud Machine 7": "why is it called cloud machine 7 anyways".
    public static func defaultName(taken: some Sequence<String>, base: String, numbered: (Int) -> String, folder: String? = nil) -> String {
        let taken = Array(taken)
        let candidates = [base] + (2...(taken.count + 2)).map(numbered)
        let reply = CloudMachineRules().call("cloud_machine_default_name", DefaultNameRequest(taken: taken, candidates: candidates, folder: folder),
                                             as: DefaultNameReply.self)
        return reply?.name ?? base
    }
}

extension Collection<CloudMachine> {
    /// The ids of the store's machines the account's list did not name (`listed`): kept for a pin.
    public func keptForPin(listed: Set<String>) -> [String] {
        let request = KeptForPinRequest(machines: Array(self), listed: listed.sorted())
        return CloudMachineRules().call("cloud_machine_kept_for_pin", request, as: KeptForPinReply.self)?.ids ?? []
    }
}

/// The generic rules' requests and answers (file level: a generic function nests no types).
private struct DefaultNameRequest: Encodable {
    var taken: [String]
    var candidates: [String]
    var folder: String?
}

private struct DefaultNameReply: Decodable { var name: String? }

private struct KeptForPinRequest: Encodable {
    var machines: [CloudMachine]
    var listed: [String]
}

private struct KeptForPinReply: Decodable { var ids: [String] }

/// The account's machine cap, from `GET /api/vm`'s `limits` (cmux-cloud-machine `limits.rs`).
public struct CloudMachineLimits: Sendable, Hashable, Codable {
    /// Most machines that may run at once. Nil: no cap. Zero: machines are closed on this plan.
    public var maxActiveVms: Int?
    /// Machines running or starting now, as the server counts them.
    public var activeVmCount: Int
    /// The plan that sets the cap (`free`, `go`, `pro`, `max`, `team`).
    public var planId: String?
    /// The memory sizes a create on this plan may ask for, smallest first.
    public var memoryOptionsMb: [Int]
    /// The vCPUs the server gives each of those sizes.
    public var vcpusByMemoryMb: [Int: Int]
    /// Sizes the server offers only with a plan upgrade, in MiB.
    public var lockedMemoryOptionsMb: [Int]?

    public init(maxActiveVms: Int?, activeVmCount: Int, planId: String? = nil,
                memoryOptionsMb: [Int] = [], vcpusByMemoryMb: [Int: Int] = [:], lockedMemoryOptionsMb: [Int]? = nil) {
        self.maxActiveVms = maxActiveVms
        self.activeVmCount = activeVmCount
        self.planId = planId
        self.memoryOptionsMb = memoryOptionsMb
        self.vcpusByMemoryMb = vcpusByMemoryMb
        self.lockedMemoryOptionsMb = lockedMemoryOptionsMb
    }

    /// Whether the plan pays for cmux Cloud.
    public var paysForCloud: Bool {
        struct Request: Encodable { var planId: String?, maxActiveVms: Int? }
        struct Reply: Decodable { var pays: Bool }
        return CloudMachineRules().call("cloud_machine_limits_pays", Request(planId: planId, maxActiveVms: maxActiveVms), as: Reply.self)?.pays ?? false
    }
}
