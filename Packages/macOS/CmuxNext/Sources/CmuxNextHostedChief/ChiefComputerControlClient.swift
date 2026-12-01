public import CmuxNextHomeEngine
public import Foundation

/// A Cloud Chief's own computer's control lease through the Worker's owner routes (backend
/// chief-brain/routes.ts, chief-brain-cc/sandbox-computer.ts), as its signed-in owner, over the same
/// brain route the profile's status and screen reads use (``HomeChiefComputerRoute``):
///
/// - `GET  v1/chiefs/<agent>/computer` answers `{ok, value: {…, control: {holder, since_ms, reason?}, entitled}}`.
/// - `POST v1/chiefs/<agent>/computer/control` `{action: take_over | hand_back}` answers `{ok, value: {control}}`.
/// - `POST v1/chiefs/<agent>/computer/input` `{op, x?, y?, to_x?, to_y?, button?, count?, text?, keys?,
///   direction?, amount?, url?}` runs one input while the person holds control and answers `{done, control}`
///   (409 `computer.not_human` otherwise).
///
/// The control and input routes take only the owner's signed-in session (403 `computer.user_origin_required`
/// for an install token or a Chief's grant): the brain route sends the signed-in user's access token.
///
/// A Chief of this Mac's own computer takes the same routes under `v1/local-chiefs/<id>` (backend
/// chief-brain/local-computer-routes.ts), its key `local:<id>` wherever an agent id goes here
/// (``HomeChiefComputerRoute/base(of:)``), plus `POST …/computer/act` for the Chief's own verbs (``act(agent:_:)``).
///
/// A refusal answers `{ok: false, error: {code, message}}` and throws ``Failure``.
public struct ChiefComputerControlClient: Sendable {
    /// What the status route says about control.
    public struct Snapshot: Equatable, Sendable {
        public var control: HomeChiefComputerControlState?
        public var entitled: Bool?
    }

    /// A refused or failed request: the HTTP status and the route's error code and message.
    public nonisolated struct Failure: LocalizedError, Equatable {
        public var status: Int
        public var code: String?
        public var message: String?

        /// The person no longer holds control (the Chief took it back, or never gave it).
        public var isNotHuman: Bool { code == "computer.not_human" }

        /// This server makes no computers, so asking again cannot help: the provision route is not deployed
        /// (404), or the Worker has no computer set up (409 `computer.unavailable`, routes.ts `handleComputerControl`).
        public var isUnavailable: Bool { status == 404 || code == "computer.unavailable" }

        public var errorDescription: String? {
            message ?? String(localized: "cloud.computerControl.noAnswer", defaultValue: "The Chief's computer did not answer. Try again in a moment.", table: "HostedChief", bundle: .localizedModule)
        }
    }

    /// A take-over request.
    public enum ControlAction: String, Sendable {
        case takeOver = "take_over"
        case handBack = "hand_back"
    }

    let send: HomeChiefHostedEngine.Send

    public init(send: @escaping HomeChiefHostedEngine.Send) {
        self.send = send
    }

    /// Whether `agent` is a computer key the routes take: an agent id (`agent_` and its ULID) or a Chief of
    /// this Mac's `local:<id>`; anything else never reaches a path.
    public static func isAgentID(_ agent: String) -> Bool {
        HomeChiefComputerRoute.base(of: agent) != nil
    }

    /// The computer key whose status route `path` is (`v1/chiefs/<agent>/computer`, `v1/local-chiefs/<id>/computer`), else nil.
    /// Rust `chief_settings.computerStatusAgent`.
    public static func agent(ofStatusPath path: String) -> String? {
        nonisolated struct Request: Encodable { let path: String }
        let agent: String?? = try? ChiefHomeRules.rule("chief_settings.computerStatusAgent", Request(path: path))
        return agent ?? nil
    }

    // MARK: Requests

    @MainActor
    public func status(agent: String) async throws -> Snapshot {
        let value = try await request("GET", agent, "computer", body: nil)
        return Self.snapshot(value)
    }

    @MainActor
    public func control(agent: String, _ action: ControlAction) async throws -> HomeChiefComputerControlState {
        let value = try await request("POST", agent, "computer/control", body: ["action": action.rawValue])
        guard let state = Self.controlState(value["control"]) else { throw Failure(status: 200, code: "bad_reply", message: nil) }
        return state
    }

    /// Set Up Computer: asks the Cloud service to give the Chief its computer (made in the background;
    /// the status route says `provisioning`, then the computer). Throws the route's refusal, or
    /// ``HomeChiefProfileView/SetUpRefusal/unavailable`` when this server makes no computers (``Failure/isUnavailable``).
    @MainActor
    public func provision(agent: String) async throws {
        do {
            _ = try await request("POST", agent, "computer/control", body: ["action": "provision"])
        } catch let failure as Failure where failure.isUnavailable {
            throw HomeChiefProfileView.SetUpRefusal.unavailable
        } catch let failure as Failure where failure.code == "computer.local_limit" {
            throw HomeChiefProfileView.SetUpRefusal.localLimit
        }
    }

    /// Deletes the computer of a Chief of this Mac (`local:<id>`) for good, which frees its slot of the owner's
    /// local-Chief computers at once: its Chief is deleted. A Cloud Chief's computer goes with its `chief.delete`.
    @MainActor
    public func delete(agent: String) async throws {
        _ = try await request("POST", agent, "computer/control", body: ["action": "delete"])
    }

    /// One of a Chief of this Mac's own verbs on its computer (`cloud_computer` through `cloud.chiefComputer`):
    /// `{op, …}` as `chief-vm computer` takes it; answers the route's value (done, image, windows, control).
    @MainActor
    public func act(agent: String, _ body: [String: Any]) async throws -> [String: Any] {
        try await request("POST", agent, "computer/act", body: body)
    }

    /// Runs one input; answers the lease the route reports with it (`{done, control}`), nil when it reports none.
    @MainActor
    public func input(agent: String, _ input: HomeChiefComputerInput) async throws -> HomeChiefComputerControlState? {
        let value = try await request("POST", agent, "computer/input", body: Self.inputBody(input))
        return Self.controlState(value["control"])
    }

    @MainActor
    private func request(_ method: String, _ agent: String, _ route: String, body: [String: Any]?) async throws -> [String: Any] {
        guard let base = HomeChiefComputerRoute.base(of: agent) else { throw Failure(status: 0, code: "not_found", message: nil) }
        // main-actor-ok: one request's action or op and its few args (a point, keys, a line of text).
        let data = try body.map { try JSONSerialization.data(withJSONObject: $0) }
        let reply = try await send(method, "\(base)/\(route)", data)
        let root = await Self.root(reply.body)
        guard (200..<300).contains(reply.status), root["ok"] as? Bool == true else {
            let error = root["error"] as? [String: Any]
            throw Failure(status: reply.status, code: error?["code"] as? String, message: error?["message"] as? String)
        }
        return root["value"] as? [String: Any] ?? [:]
    }

    // MARK: JSON

    /// A route's reply body (an act's answer can carry a screenshot), parsed off the main actor.
    @concurrent nonisolated private static func root(_ body: Data) async -> sending [String: Any] {
        (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
    }

    /// The status route's reply body as a snapshot; nil for anything but `{ok: true, value}`, and without the rules.
    /// Rust `chief_settings.computerSnapshotBody`.
    public static func statusSnapshot(_ body: Data) -> Snapshot? {
        nonisolated struct Wire: Decodable {
            let control: ControlWire?
            let entitled: Bool?
        }
        let wire: Wire?? = try? ChiefHomeRules.rule("chief_settings.computerSnapshotBody", json: String(decoding: body, as: UTF8.self))
        guard let wire = wire ?? nil else { return nil }
        return Snapshot(control: state(wire.control), entitled: wire.entitled)
    }

    static func snapshot(_ value: [String: Any]) -> Snapshot {
        Snapshot(control: controlState(value["control"]), entitled: value["entitled"] as? Bool)
    }

    /// `{holder, since_ms, reason?}`; nil for an unknown holder or another shape, and without the rules.
    /// Rust `chief_settings.computerControlState`.
    static func controlState(_ json: Any?) -> HomeChiefComputerControlState? {
        guard let json, JSONSerialization.isValidJSONObject(["control": json]),
              // main-actor-ok: one lease object (a holder, a time and a short reason).
              let data = try? JSONSerialization.data(withJSONObject: ["control": json], options: [.withoutEscapingSlashes]) else { return nil }
        let wire: ControlWire?? = try? ChiefHomeRules.rule("chief_settings.computerControlState", json: String(decoding: data, as: UTF8.self))
        return state(wire ?? nil)
    }

    /// A lease as the rules answer it (`{holder, sinceMs, reason?}`).
    private nonisolated struct ControlWire: Decodable {
        let holder: String
        let sinceMs: Int64
        let reason: String?
    }

    private static func state(_ wire: ControlWire?) -> HomeChiefComputerControlState? {
        guard let wire, let holder = HomeChiefComputerHolder(rawValue: wire.holder) else { return nil }
        return HomeChiefComputerControlState(holder: holder, sinceMs: wire.sinceMs, reason: wire.reason)
    }

    /// One input as the input route takes it: Rust `chief_settings.computerInputBody`; without the rules, an empty
    /// body (the route refuses it).
    public static func inputBody(_ input: HomeChiefComputerInput) -> [String: Any] {
        nonisolated struct Request: Encodable { let input: HomeChiefComputerInput }
        return (try? ChiefHomeRules.ruleObject("chief_settings.computerInputBody", Request(input: input))) ?? [:]
    }

    /// `send`, with each status read's lease (`GET v1/chiefs/<agent>/computer`'s `control` and
    /// `entitled`) handed to `store`: the profile tab's own status cadence keeps its Take Over bar
    /// current, with no read of its own.
    public static func feeding(_ send: @escaping HomeChiefHostedEngine.Send, into store: ChiefComputerControlStore) -> HomeChiefHostedEngine.Send {
        { [weak store] method, path, body in
            let reply = try await send(method, path, body)
            if method == "GET", reply.status == 200, let agent = agent(ofStatusPath: path) {
                store?.ingest(agent: agent, statusBody: reply.body)
            }
            return reply
        }
    }
}
