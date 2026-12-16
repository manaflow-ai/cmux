public import CmuxNextControl
import CmuxNextSettings
public import Foundation

/// The control socket's any-content pane methods (Packages/Shared/CmuxRemoteLayerKit/PROTOCOL.md, "Opening a pane"
/// and "Which helpers cmux shows"): opening, the helpers the person added, and reading and driving panes; in DEV
/// builds also `debug.remote_layer`. The App registers them and opens the tabs.
///
/// SECURITY: no method adds a helper or trusts a build. `remoteLayer.open` and `remoteLayer.helpers.add` ask the person
/// on cmux's approval card and wait for their click; the card names the program that asked, from the kernel's peer
/// pid, never from the request. A new build of a helper built on this Mac runs in Preview, which none of the person's
/// input reaches, until they click Use This Build on it.
public enum RemoteLayerControlMethods {
    /// How long `remoteLayer.open` and `remoteLayer.helpers.add` may wait for the person's answer on the card, as an
    /// action that waits for a person (`ActionDescriptor.personDeadline`); the card gives up first
    /// (``RemoteLayerApprovalPrompt/lifetime``), so the caller always hears its answer.
    public static let personWait: Duration = .seconds(200)

    /// `caller`: the process on a call's connection. `open`: opens an admitted helper's tab where the App puts tabs.
    public static func make(_ panes: RemoteLayerPanes, appBundle: URL, caller: @escaping @Sendable (ControlCall) async -> ControlCallerProcess?,
                            open: @escaping @MainActor @Sendable ([String: Any], RemoteLayerHelperSource?) -> [String: Any]) -> [ControlMethod] {
        var methods: [ControlMethod] = [
            .async("remoteLayer.open") { call in
                let params = call.params.mapValues(\.foundationObject)
                let source: RemoteLayerHelperSource?
                do { source = try RemoteLayerPanes.source(params, appBundle: appBundle) } catch { return try answer(["error": "\(error)"]) }
                var admitted = Admission()
                if let source { admitted = await admission(source, panes: panes, asker: await caller(call)) }
                if let refusal = admitted.refusal { return try answer(refusal) }
                // The person's word on the card, for one start of an added helper whose code is not sealed: the tab
                // this call opens carries it, no other.
                let once = admitted.once
                return try await opened({ params, source in panes.opening(once: once) { open(params, source) } }, call, source)
            }.withDeadline(.fixed(personWait)),
            .async("remoteLayer.helpers.add") { call in
                guard let path = call.params["path"]?.stringValue else { return try answer(["error": "pass path", "code": "invalid_params"]) }
                let check = await panes.check(path: path)
                guard let signer = check.signer else { return try answer(["error": check.problem ?? "not signed", "added": false]) }
                if check.isAdded { return try answer(["added": true, "already": true]) }
                let said = await panes.ask(signer, changed: check.changed, requester: requester(await caller(call)))
                if said != .added { return try answer(refusal(said, path: signer.path).merging(["added": false]) { $1 }) }
                return try answer(["added": true, "answer": said.rawValue])
            }.withDeadline(.fixed(personWait)),
            .async("remoteLayer.helpers.list") { _ in
                try answer(["helpers": await panes.approvals.all().map(RemoteLayerHelperApprovals.json)])
            },
            .async("remoteLayer.helpers.remove") { call in
                guard let query = call.params["helper"]?.stringValue else { return try answer(["error": "pass helper", "code": "invalid_params"]) }
                guard let removed = await panes.approvals.remove(query) else { return try answer(["error": "no added helper \(query)", "code": "not_found"]) }
                // Trust only narrows: its open tabs stop showing it now (each start checks the list again).
                let stopped = await panes.restartTabs(showing: removed.path)
                return try answer(["removed": RemoteLayerHelperApprovals.json(removed), "stopped_tabs": stopped])
            },
            .async("remoteLayer.helpers.reload") { call in
                // Grants nothing: a new build of a helper built on this Mac starts in Preview until the person uses it.
                guard let query = call.params["helper"]?.stringValue else { return try answer(["error": "pass helper", "code": "invalid_params"]) }
                guard let (helper, restarted) = await panes.reload(query) else { return try answer(["error": "no added helper \(query)", "code": "not_found"]) }
                return try answer(["helper": RemoteLayerHelperApprovals.json(helper), "restarted_tabs": restarted])
            },
            .async("remoteLayer.helpers.check") { call in
                if let path = call.params["path"]?.stringValue { return try answer(await panes.check(path: path).json) }
                if let socket = call.params["socket"]?.stringValue { return try answer(await panes.check(socket: socket).json) }
                return try answer(["error": "pass path or socket", "code": "invalid_params"])
            },
            .mainActor("remoteLayer.state") { call in .value(try answer(panes.state(tab: call.params["tab"]?.stringValue))) },
            .mainActor("remoteLayer.tree") { call in .value(try answer(tab(call, panes.tree(tab:)))) },
            .mainActor("remoteLayer.restart") { call in .value(try answer(tab(call, panes.restart(tab:)))) },
            // Quits the tab's helper and leaves the tab, which offers to start it again (`cmux tab close` closes it).
            .mainActor("remoteLayer.quit") { call in .value(try answer(tab(call, panes.quit(tab:)))) },
        ]
        #if DEBUG
        methods.append(.mainActor("debug.remote_layer") { call in .value(try answer(panes.debug(call.params.mapValues(\.foundationObject)))) })
        #endif
        return methods
    }

    /// What `remoteLayer.open` does with a helper: open its tab, or refuse (``refusal``, the reply).
    nonisolated struct Admission {
        /// Nil when the tab opens.
        var refusal: [String: Any]?
        /// The person's word on the card, which the tab's first start carries: the helper's code is not sealed
        /// (``RemoteLayerCode/sealed``), so an added one is shown only on their word for each start, and their Add of
        /// it counts for its first.
        var once: RemoteLayerHelperSigner?
    }

    /// The refusal to reply, nil when cmux shows `source`'s helper (``admission(_:panes:asker:)``).
    nonisolated static func admit(_ source: RemoteLayerHelperSource, panes: RemoteLayerPanes, asker: ControlCallerProcess?) async -> [String: Any]? {
        await admission(source, panes: panes, asker: asker).refusal
    }

    /// Whether cmux shows `source`'s helper: cmux's own, one the person added, asked about now if need be, or a new
    /// build of one built on this Mac, which opens in Preview. An unsigned helper or one the person declines never
    /// opens a tab. An added helper whose code is not sealed is asked about for this start.
    nonisolated static func admission(_ source: RemoteLayerHelperSource, panes: RemoteLayerPanes, asker: ControlCallerProcess?) async
        -> Admission {
        let check = switch source {
        case .launch(let path, _): await panes.check(path: path)
        case .attach(let socket): await panes.check(socket: socket)
        }
        if let signer = check.signer, check.asksEachStart {
            let answer = await panes.askOnce(signer, requester: requester(asker))
            return answer == .added ? Admission(once: signer) : Admission(refusal: refusal(answer, path: signer.path, once: true))
        }
        if check.isAdded || check.changed { return Admission() }
        guard let signer = check.signer else { return Admission(refusal: ["error": check.problem ?? "not signed", "code": "not_signed"]) }
        let answer = await panes.ask(signer, changed: check.changed, requester: requester(asker))
        return answer == .added ? Admission(once: signer) : Admission(refusal: refusal(answer, path: signer.path))
    }

    /// The reply for a question the person did not answer with Add: what happened, and its code (`declined`, a repeat
    /// of a decline too, or `timed_out`). `once`: the question was whether to show an added helper this one time.
    nonisolated static func refusal(_ answer: RemoteLayerApprovalAnswer, path: String, once: Bool = false) -> [String: Any] {
        let message = switch answer {
        case .added, .declined: once ? "the person declined to show \(path) this time" : "the person declined to add \(path)"
        case .declinedRecently: "the person declined \(path) less than 2 minutes ago; cmux did not ask again"
        case .timedOut: once ? "the person did not answer; \(path) is not shown" : "the person did not answer; \(path) is not added"
        }
        return ["error": message, "code": answer.code]
    }

    /// Who the approval card says asked: the kernel's peer process, inside cmux or outside it.
    nonisolated static func requester(_ process: ControlCallerProcess?) -> RemoteLayerApprovalRequester {
        guard let process else { return .outsideCmux("an unknown program") }
        guard let name = process.name else { return process.insideCmux ? .cmuxTerminal : .outsideCmux("an unknown program") }
        return process.insideCmux ? .insideCmux(name) : .outsideCmux(name)
    }

    /// The admitted helper's tab, opened on the main actor: one tab per call.
    private static func opened(_ open: @MainActor @Sendable ([String: Any], RemoteLayerHelperSource?) -> [String: Any], _ call: ControlCall,
                               _ source: RemoteLayerHelperSource?) throws -> JSONValue {
        try answer(open(call.params.mapValues(\.foundationObject), source))
    }

    private static func tab(_ call: ControlCall, _ body: @MainActor (String) -> [String: Any]) -> [String: Any] {
        guard let tab = call.params["tab"]?.stringValue else { return ["error": "pass tab"] }
        return body(tab)
    }

    /// The reply, or for one that says `error` a control error (the CLI exits non-zero, MCP fails the call) with
    /// `code` (`not_added`, `declined`, `timed_out`, `not_signed`, ...) and the reply as its data.
    nonisolated static func answer(_ object: [String: Any]) throws -> JSONValue {
        let value = JSONValue(foundation: object) ?? .null
        guard let error = object["error"] as? String else { return value }
        throw ControlError(code: object["code"] as? String ?? "remote_layer", message: error, data: value)
    }
}
