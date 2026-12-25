import Foundation
import CmuxNextSettings
import Darwin
import CmuxNextCompat

/// Per-connection authorization state, owned by the connection's task.
struct ControlAuthorizer: Sendable {
    let configuration: ControlSocketServer.Configuration
    let peer: ControlSocketServer.Peer
    /// Answers `auth.session.request` with its own peer checks and the person's consent, ahead of the access
    /// mode (NIGHTLY only).
    let consent: SessionConsentResponder?

    init(configuration: ControlSocketServer.Configuration, peer: ControlSocketServer.Peer,
         consent: SessionConsentResponder? = nil) {
        self.configuration = configuration
        self.peer = peer
        self.consent = consent
    }

    static let accessDenied = "ERROR: Access denied - only processes started inside cmux can connect"
    /// The refusal of a helper app the person gave no access to cmux (and of what it starts).
    static let helperDenied = "ERROR: Access denied - this helper app has no access to cmux; the person gives it when they add the app"

    /// The response line for one request line, and whether to keep the
    /// connection open.
    mutating func respond(to rawLine: String, router: ControlRouter, connection: ControlConnectionID = .inProcess) async -> (String?, Bool) {
        let line = Self.unwrapEnvelopes(rawLine.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !line.isEmpty else { return (nil, true) }
        // The consent request checks its peer itself (uid, any valid signature, then the person's answer) and
        // closes the connection after its one answer, whatever the access mode admits.
        if configuration.accessMode != .off, let consent, let request = consent.request(in: line) {
            return (await consent.respond(to: request, peer: peer.consent), false)
        }
        let isJSON = line.hasPrefix("{")
        let loweredVerb = isJSON ? "" : line.split(separator: " ", maxSplits: 1).first.map { $0.lowercased() } ?? ""
        switch admission {
        case .refused: return (Self.accessDenied, false)
        case .helperWithoutAccess: return (Self.helperDenied, false)
        case .admitted: break
        case .helper(let pid, let helper):
            // SECURITY: a helper's request passes its policy before the router sees it (``ControlHelperPolicy``).
            if let refused = Self.helperRefusal(line, isJSON: isJSON, verb: loweredVerb, helper: helper, pid: pid,
                                                record: configuration.helpers.record) { return (refused, true) }
        }
        if loweredVerb == "auth" {
            return ("OK: Authentication not required", true)
        } else if isJSON, case .success(let request) = ControlRouter.decode(line), request.method == "auth.login" {
            return (ControlRouter.encode(id: request.id, result: .success(["authenticated": true])), true)
        }
        return (await router.response(forLine: line, connection: connection), true)
    }

    /// The `events.stream` request in `rawLine`, when this connection is admitted.
    func eventStreamRequest(_ rawLine: String) -> ControlRequest? {
        let line = Self.unwrapEnvelopes(rawLine.trimmingCharacters(in: .whitespacesAndNewlines))
        guard line.hasPrefix("{"), case .success(let request) = ControlRouter.decode(line),
              request.method == ControlRouter.eventStreamMethod else { return nil }
        switch admission {
        case .admitted: return request
        // A helper's refused stream is answered by ``respond(to:router:connection:)``, as any refused request.
        case .helper(_, let helper): return ControlHelperPolicy.refusal(request, access: helper.access) == nil ? request : nil
        case .refused, .helperWithoutAccess: return nil
        }
    }

    /// The pid of the helper this connection is, when it is an admitted helper's.
    var helperPID: pid_t? {
        if case .helper(let pid, _) = admission { return pid }
        return nil
    }

    var isPeerAdmitted: Bool {
        switch admission {
        case .admitted, .helper: true
        case .refused, .helperWithoutAccess: false
        }
    }

    /// Whose connection this is, by the kernel's peer pid, asked on every request line: a level the person took
    /// away from a helper is gone on its next request.
    var admission: ControlPeerAdmission {
        guard configuration.accessMode != .off, peer.uid == getuid() else { return .refused }
        // A helper an any-content pane started, and what it starts, is another app shown in cmux, not a program the
        // person runs: in both modes it is admitted only as that helper, at the level the person gave it
        // (PROTOCOL.md, "Isolation and safety"). In `cmuxOnly` too: the person allowed this one by name.
        let helpers = configuration.untrustedProcesses()
        if let pid = peer.pid, let root = ControlPeerAncestry.system.root(of: pid, among: helpers) {
            return configuration.helpers.grant(root).map { .helper(root, $0) } ?? .helperWithoutAccess
        }
        switch configuration.accessMode {
        case .off: return .refused
        case .automation: return .admitted
        case .cmuxOnly:
            guard let pid = peer.pid else { return .refused }
            return ControlPeerAncestry.system.isInside(pid, ancestor: configuration.trustedAncestor,
                                                       executables: configuration.trustedExecutables,
                                                       untrusted: helpers) ? .admitted : .refused
        }
    }

    /// The reply that refuses a helper's request line, nil when it may run; either way the request is counted and
    /// logged under the helper's name.
    static func helperRefusal(_ line: String, isJSON: Bool, verb: String, helper: ControlHelperPeer, pid: pid_t,
                              record: (pid_t, String, String?) -> Void) -> String? {
        var method = verb
        var id: JSONValue?
        var refusal: ControlError?
        if isJSON {
            // A line that does not decode is the router's to answer: it runs nothing.
            guard case .success(let request) = ControlRouter.decode(line) else { return nil }
            (method, id) = (request.method, request.id)
            refusal = ControlHelperPolicy.refusal(request, access: helper.access)
        } else {
            refusal = ControlHelperPolicy.refusal(textVerb: verb)
        }
        record(pid, method, refusal?.code)
        controlHelperLog.notice("helper \(helper.id, privacy: .public) (\(helper.access.rawValue, privacy: .public)) \(method, privacy: .public): \(refusal?.code ?? "allowed", privacy: .public)")
        guard let refusal else { return nil }
        return isJSON ? ControlRouter.encode(id: id, error: refusal) : "ERROR: \(refusal.message)"
    }

    /// Strips the CLI's optional line prefixes: the capability envelope
    /// (`_cmux_capability_v1 <token> `) and the automation origin
    /// (`__cmux_automation_origin <base64> `). cmux-next does not verify
    /// capabilities yet, so a capability never widens access.
    static func unwrapEnvelopes(_ line: String) -> String {
        var current = Substring(line)
        for prefix in ["_cmux_capability_v1 ", "__cmux_automation_origin "] where current.hasPrefix(prefix) {
            let rest = current.dropFirst(prefix.count)
            let parts = rest.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, let after = parts.last else { return String(current) }
            current = after
        }
        return String(current)
    }
}
