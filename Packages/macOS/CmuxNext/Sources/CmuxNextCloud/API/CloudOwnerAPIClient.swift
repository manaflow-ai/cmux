public import CMUXAuthCore
public import Foundation

/// The person's own calls on the cmux-next API Worker (`ownerAPIBaseURL`; cx-kvmz), outside the op path: the keyed
/// acpmux start and its person_holds check on a Cloud machine of the app server link, a fork run, the person's
/// hand-offs and their turns (CloudHandoffs.swift, CloudHandoffTurns.swift) and the GitHub App routes.
///
/// Every call but the keyed start is the daemon's `cloud.owner.*` (cmux-cloud-api `owner.rs`, through the bundled
/// cmux's `cmux cloud api`; ``daemon(_:_:timeout:)``): the requests, their deadlines and every refusal's reading are
/// Rust's, and this type only forwards.
///
/// The keyed start carries the person key as the call's stdin tail, never an argv, JSON or env value (``acpmuxKeyedStart``).
public struct CloudOwnerAPIClient: Sendable {
    public struct ForkRunChild: Sendable, Equatable, Decodable {
        public var id: String
        public var harness: String
        public var state: String
        public var machineId: String?
        public var error: String?

        public init(id: String, harness: String, state: String, machineId: String?, error: String?) {
            self.id = id
            self.harness = harness
            self.state = state
            self.machineId = machineId
            self.error = error
        }
    }
    public typealias AccessToken = @Sendable () async throws -> String
    /// The cmux team (`team_…`) whose machine this is: the install token's team claim.
    public typealias TeamID = @Sendable () async -> String?

    public let baseURL: URL
    let accessToken: AccessToken
    let teamID: TeamID
    /// A tagged dev build's cloud data space (``CloudConfiguration/buildSpace``); none for nightly; a misconfigured dev build's requests throw.
    let buildSpace: CMUXBuildSpaceState

    /// The bundled cmux that runs the daemon's calls (``CloudAuth/machineIO``); nil: they answer "cmux is not available".
    let machineIO: CloudMachineIO?
    /// The `cmux cloud api` child's run (request on stdin, stdout back); nil: ``machineIO``'s. A test passes its own.
    var daemonCall: (@Sendable (_ input: Data, _ timeout: Duration) async throws -> Data)?

    public init(baseURL: URL, accessToken: @escaping AccessToken, teamID: @escaping TeamID, buildSpace: CMUXBuildSpaceState,
                machineIO: CloudMachineIO? = nil) {
        self.baseURL = baseURL
        self.accessToken = accessToken
        self.teamID = teamID
        self.buildSpace = buildSpace
        self.machineIO = machineIO
    }

    /// `cloud.<call>` with `args` on the daemon, as this person (`auth: owner`) in ``teamID``'s team: its body as JSON,
    /// or its failure as a ``CloudAPIError`` (``CloudDaemon/daemon(_:_:timeout:)``). `timeout` bounds the child; a
    /// misconfigured dev build refuses before anything runs.
    func daemon(_ call: String, _ args: [String: any Sendable], timeout: Duration, tail: Data? = nil) async throws -> Data {
        try buildSpace.check()
        let accessToken = accessToken
        var client = CloudDaemon.workerMachines(baseURL: baseURL, accessToken: { try await accessToken() }, teamID: teamID,
                                                   machineIO: machineIO, buildSpace: buildSpace)
        client.daemonCall = daemonCall
        return try await client.daemon(call, args, timeout: timeout, tail: tail)
    }

    /// The daemon's bound for a call whose own deadline (Rust's) is `deadline`: its answer comes back before the child is killed.
    static func bound(_ deadline: Duration) -> Duration { deadline + .seconds(10) }

    /// `cloud.owner.acpmux_keyed_start` (`POST /v1/cloud/machines/{machine}/acpmux/keyed-start`, 100 s): restarts the
    /// machine's acpmux with this app's person key. `writeKey` writes the key line (`keyLineLength` bytes) from the
    /// caller's own zeroed buffer; the bytes go to the `cmux cloud api` child as the call's stdin tail (never argv or
    /// JSON) and Rust sends them as the request body only, wiping them after (`owner.rs`); this copy is zeroed once the
    /// child has them. Answers the new daemon run (`personInstance`). The call is never retried.
    public func acpmuxKeyedStart(_ machine: String, keyLineLength: Int, writeKey: (OutputStream) -> Bool) async throws -> String {
        try await acpmuxKeyedStart(machine, keyLineLength: keyLineLength, nonce: nil, mayRestart: true, writeKey: writeKey).instance
    }

    /// A keyed start's answer: the keyed daemon run, and what it answered to the person_holds check for the call's nonce
    /// when the same exec gave it (cmux#73990; the caller checks the proof against its own key).
    public struct KeyedStart: Sendable, Equatable {
        public struct Holds: Sendable, Equatable, Decodable {
            public var instance: String
            public var proof: String
            public init(instance: String, proof: String) { self.instance = instance; self.proof = proof }
        }
        public var instance: String
        public var holds: Holds?
        public init(instance: String, holds: Holds?) { self.instance = instance; self.holds = holds }
    }

    /// ``acpmuxKeyedStart(_:keyLineLength:writeKey:)`` that also asks: `nonce` (64 hex), the person_holds check in the
    /// same exec, its line after the key line in the body; `mayRestart` false, a machine that takes the key only by a
    /// restart of its daemon refuses (`cloud.acpmux.needs_restart`) instead. A service older than both refuses the body.
    public func acpmuxKeyedStart(_ machine: String, keyLineLength: Int, nonce: String?, mayRestart: Bool, writeKey: (OutputStream) -> Bool) async throws -> KeyedStart {
        let stream = OutputStream.toMemory()
        stream.open()
        var wrote = writeKey(stream)
        if wrote, let nonce { wrote = Self.write(Data((nonce + "\n").utf8), to: stream) }
        stream.close()
        let length = keyLineLength + (nonce.map { $0.utf8.count + 1 } ?? 0)
        guard wrote, var key = stream.property(forKey: .dataWrittenToMemoryStreamKey) as? Data, key.count == length else {
            throw CloudAPIError.transport("the key did not reach the request body")
        }
        defer { key.resetBytes(in: 0..<key.count) }
        struct Started: Decodable { var personInstance: String; var holds: KeyedStart.Holds? }
        var args: [String: any Sendable] = ["machine": machine, "key_length": length]
        if !mayRestart { args["restart"] = "never" }
        let data = try await daemon("owner.acpmux_keyed_start", args, timeout: Self.bound(.seconds(100)), tail: key)
        let started = try CloudMachineRules().answer(data, as: Started.self, context: "cloud.owner.acpmux_keyed_start")
        return KeyedStart(instance: started.personInstance, holds: started.holds)
    }

    /// Writes all of `data` to `stream`; false when it took less.
    private static func write(_ data: Data, to stream: OutputStream) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return data.isEmpty }
            return stream.write(base, maxLength: raw.count) == raw.count
        }
    }

    /// `cloud.owner.acpmux_person_holds` (`POST /v1/cloud/machines/{machine}/acpmux/person-holds {nonce}`, 40 s): what
    /// the machine's acpmux answers to `_acpmux/person_holds`. The caller checks the proof against its own key.
    @concurrent public func acpmuxPersonHolds(_ machine: String, nonce: String) async throws -> (instance: String, proof: String) {
        struct Holds: Decodable { var instance: String; var proof: String }
        let data = try await daemon("owner.acpmux_person_holds", ["machine": machine, "nonce": nonce], timeout: Self.bound(.seconds(40)))
        let holds = try CloudMachineRules().answer(data, as: Holds.self, context: "cloud.owner.acpmux_person_holds")
        return (holds.instance, holds.proof)
    }

}

/// The Slack integration's calls (Settings' Slack page): cmux-cloud-api's `owner.slack` and `owner.slack_awake`
/// (`slack.rs`) send them, wait 20 s and check the answers; the app only names the call.
extension CloudDaemon {
    /// One of the three fixed Slack routes by its HTTP method (`GET` the connection, `POST` an install link,
    /// `DELETE` the connection, answered `{}`), or "use your own bot name" (`ownBot`: `POST /v1/slack/apps`).
    /// Sent with this Mac's install token (auth `worker`). The configuration token goes to the daemon on stdin, in this
    /// one request; nothing here stores, caches or logs it, and a refusal of it carries no text the service wrote.
    @concurrent public func slackRequest(method: String, ownBot: (configToken: String, name: String?)? = nil) async throws -> Data {
        var args: [String: any Sendable]
        if let ownBot {
            args = ["route": "create_app", "configToken": ownBot.configToken]
            if let name = ownBot.name { args["name"] = name }
        } else {
            switch method {
            case "GET": args = ["route": "connection"]
            case "POST": args = ["route": "install_link"]
            case "DELETE": args = ["route": "disconnect"]
            default: throw CloudAPIError.transport("unsupported Slack request method")
            }
        }
        return try await daemon("owner.slack", args, timeout: CloudOwnerAPIClient.bound(.seconds(20)), auth: "worker")
    }

    /// RFD 0123's owner setting: `GET /v1/chiefs/<chief>/slack-awake?days=7` when `allowance` is nil, else `PUT`
    /// `{allowance_seconds}` (`.some(nil)`: back to the 2 h default), with the person's own Stack session (auth `owner`).
    /// `chief` is an `agent_` id; anything else never leaves the app. Answers the reply's `value`.
    @concurrent public func slackAwake(chief: String, allowance: Int?? = nil) async throws -> Data {
        guard Self.isChiefID(chief) else { throw CloudAPIError.transport("not a Chief id") }
        var args: [String: any Sendable] = ["chief": chief]
        if case .some(let seconds) = allowance { args["allowance"] = seconds.map { $0 as any Sendable } ?? NSNull() }
        return try await daemon("owner.slack_awake", args, timeout: CloudOwnerAPIClient.bound(.seconds(20)), auth: "owner")
    }

    /// A Chief id: `agent_` and 26 Crockford base32 digits (cmux-cloud-api checks it again).
    static func isChiefID(_ id: String) -> Bool {
        CloudGitHubFastPath.isValidChiefID(id)
    }
}

nonisolated extension CloudGitHubFastPath {
    static func equalsASCIIIgnoreCase(_ a: String, _ b: String) -> Bool {
        let au = a.utf8, bu = b.utf8
        guard au.count == bu.count else { return false }
        var ia = au.startIndex, ib = bu.startIndex
        while ia < au.endIndex {
            let ba = au[ia], bb = bu[ib]
            if ba != bb {
                let la = (ba >= 0x41 && ba <= 0x5A) ? (ba | 0x20) : ba
                let lb = (bb >= 0x41 && bb <= 0x5A) ? (bb | 0x20) : bb
                if la != lb { return false }
                if ba >= 0x80 || bb >= 0x80 { return a.lowercased() == b.lowercased() }
            }
            au.formIndex(after: &ia); bu.formIndex(after: &ib)
        }
        return true
    }

    static func equalsASCIIIgnoreCase(_ a: String, lowerLiteral: StaticString) -> Bool {
        let au = a.utf8
        guard au.count == lowerLiteral.utf8CodeUnitCount else { return false }
        return lowerLiteral.withUTF8Buffer { nb in
            var ia = au.startIndex, k = 0
            while k < nb.count {
                let ba = au[ia]
                let la = (ba >= 0x41 && ba <= 0x5A) ? (ba | 0x20) : ba
                if la != nb[k] { return false }
                au.formIndex(after: &ia); k += 1
            }
            return true
        }
    }

    static func containsASCIIIgnoreCase(_ haystack: String, lowerLiteral: StaticString) -> Bool {
        let h = Array(haystack.utf8), m = lowerLiteral.utf8CodeUnitCount
        guard h.count >= m else { return false }
        return lowerLiteral.withUTF8Buffer { nb in
            let limit = h.count - m
            var i = 0
            while i <= limit {
                var ok = true, k = 0
                while k < m {
                    let b = h[i + k]
                    let lowered = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
                    if lowered != nb[k] { ok = false; break }
                    k += 1
                }
                if ok { return true }
                i += 1
            }
            return false
        }
    }

    /// Matches `^team_[0-9a-f]{20}$`.
    static func isValidTeamID(_ team: String) -> Bool {
        let bytes = Array(team.utf8)
        guard bytes.count == 25,
              bytes[0] == 0x74 && bytes[1] == 0x65 && bytes[2] == 0x61
                && bytes[3] == 0x6D && bytes[4] == 0x5F else { return false }
        var i = 5
        while i < 25 {
            let b = bytes[i]
            guard (b >= 0x30 && b <= 0x39) || (b >= 0x61 && b <= 0x66) else { return false }
            i += 1
        }
        return true
    }

    /// Matches `^[A-Za-z0-9_.-]{1,100}$`.
    static func isValidRepoOwner(_ owner: String) -> Bool {
        let utf8 = owner.utf8
        guard utf8.count >= 1 && utf8.count <= 100 else { return false }
        for b in utf8 where !(isAlnumOrHyphen(b) || b == 0x5F || b == 0x2E) { return false }
        return true
    }

    /// Matches `^agent_[0-9A-HJKMNP-TV-Z]{26}$` (Crockford base32 uppercase).
    static func isValidChiefID(_ id: String) -> Bool {
        let bytes = Array(id.utf8)
        guard bytes.count == 32,
              bytes[0] == 0x61 && bytes[1] == 0x67 && bytes[2] == 0x65
                && bytes[3] == 0x6E && bytes[4] == 0x74 && bytes[5] == 0x5F else { return false }
        var i = 6
        while i < 32 {
            let b = bytes[i]
            let ok = (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x48)
                || (b >= 0x4A && b <= 0x4B) || (b >= 0x4D && b <= 0x4E)
                || (b >= 0x50 && b <= 0x54) || (b >= 0x56 && b <= 0x5A)
            if !ok { return false }
            i += 1
        }
        return true
    }

    static func isASCIIDigits(_ s: String) -> Bool {
        for b in s.utf8 where b < 0x30 || b > 0x39 { return false }
        return true
    }

    /// FNV-1a 64 over `code`, `\n`, `installationID`, `\n`, `setupAction` without intermediate String allocation.
    static func idempotencyKey(state: String, code: String?, installationID: String?, setupAction: String?) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        @inline(__always) func feed(_ s: String?) {
            guard let s else { return }
            for byte in s.utf8 { hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3 }
        }
        @inline(__always) func feedNewline() { hash = (hash ^ 0x0A) &* 0x0000_0100_0000_01b3 }
        feed(code); feedNewline(); feed(installationID); feedNewline(); feed(setupAction)
        let suffix = state.suffix(40)
        var out = String()
        out.reserveCapacity(9 + suffix.utf8.count + 17)
        out.append("complete:"); out.append(contentsOf: suffix); out.append(":")
        out.append(String(unsafeUninitializedCapacity: 16) { buf in
            var h = hash, idx = 15
            while idx >= 0 {
                let nib = UInt8(h & 0xF)
                buf[idx] = nib < 10 ? (0x30 &+ nib) : (0x57 &+ nib)
                h >>= 4; idx -= 1
            }
            return 16
        })
        return out
    }
}
