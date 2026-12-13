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
    /// `caller`: the process on a call's connection. `open`: opens an admitted helper's tab where the App puts tabs.
    public static func make(_ panes: RemoteLayerPanes, appBundle: URL, caller: @escaping @Sendable (ControlCall) async -> ControlCallerProcess?,
                            open: @escaping @MainActor @Sendable ([String: Any], RemoteLayerHelperSource?) -> [String: Any]) -> [ControlMethod] {
        var methods: [ControlMethod] = [
            .async("remoteLayer.open") { call in
                let params = call.params.mapValues(\.foundationObject)
                let source: RemoteLayerHelperSource?
                do { source = try RemoteLayerPanes.source(params, appBundle: appBundle) } catch { return reply(["error": "\(error)"]) }
                if let source, let refusal = await admit(source, panes: panes, asker: await caller(call)) { return reply(refusal) }
                return await opened(open, call, source)
            },
            .async("remoteLayer.helpers.add") { call in
                guard let path = call.params["path"]?.stringValue else { return reply(["error": "pass path"]) }
                let check = await panes.check(path: path)
                guard let signer = check.signer else { return reply(["error": check.problem ?? "not signed", "added": false]) }
                if check.isAdded { return reply(["added": true, "already": true]) }
                let answer = await panes.ask(signer, changed: check.changed, requester: requester(await caller(call)))
                return reply(["added": answer == .added, "answer": answer.rawValue])
            },
            .async("remoteLayer.helpers.list") { _ in
                reply(["helpers": await panes.approvals.all().map(RemoteLayerHelperApprovals.json)])
            },
            .async("remoteLayer.helpers.remove") { call in
                guard let query = call.params["helper"]?.stringValue else { return reply(["error": "pass helper"]) }
                guard let removed = await panes.approvals.remove(query) else { return reply(["error": "no added helper \(query)"]) }
                // Trust only narrows: its open tabs stop showing it now (each start checks the list again).
                let stopped = await panes.restartTabs(showing: removed.path)
                return reply(["removed": RemoteLayerHelperApprovals.json(removed), "stopped_tabs": stopped])
            },
            .async("remoteLayer.helpers.reload") { call in
                // Grants nothing: a new build of a helper built on this Mac starts in Preview until the person uses it.
                guard let query = call.params["helper"]?.stringValue else { return reply(["error": "pass helper"]) }
                guard let (helper, restarted) = await panes.reload(query) else { return reply(["error": "no added helper \(query)"]) }
                return reply(["helper": RemoteLayerHelperApprovals.json(helper), "restarted_tabs": restarted])
            },
            .async("remoteLayer.helpers.check") { call in
                if let path = call.params["path"]?.stringValue { return reply(await panes.check(path: path).json) }
                if let socket = call.params["socket"]?.stringValue { return reply(await panes.check(socket: socket).json) }
                return reply(["error": "pass path or socket"])
            },
            .mainActor("remoteLayer.state") { call in .value(reply(panes.state(tab: call.params["tab"]?.stringValue))) },
            .mainActor("remoteLayer.tree") { call in .value(reply(tab(call, panes.tree(tab:)))) },
            .mainActor("remoteLayer.restart") { call in .value(reply(tab(call, panes.restart(tab:)))) },
            // Quits the tab's helper and leaves the tab, which offers to start it again (`cmux tab close` closes it).
            .mainActor("remoteLayer.quit") { call in .value(reply(tab(call, panes.quit(tab:)))) },
        ]
        #if DEBUG
        methods.append(.mainActor("debug.remote_layer") { call in .value(reply(panes.debug(call.params.mapValues(\.foundationObject)))) })
        #endif
        return methods
    }

    /// Nil when cmux shows `source`'s helper (cmux's own, one the person added, asked about now if need be, or a new
    /// build of one built on this Mac, which opens in Preview); else the refusal to reply. An unsigned helper or one
    /// the person declines never opens a tab.
    nonisolated static func admit(_ source: RemoteLayerHelperSource, panes: RemoteLayerPanes, asker: ControlCallerProcess?) async -> [String: Any]? {
        let check = switch source {
        case .launch(let path, _): await panes.check(path: path)
        case .attach(let socket): await panes.check(socket: socket)
        }
        if check.isAdded || check.changed { return nil }
        guard let signer = check.signer else { return ["error": check.problem ?? "not signed", "code": "not_signed"] }
        let answer = await panes.ask(signer, changed: check.changed, requester: requester(asker))
        return answer == .added ? nil : ["error": "the person did not add \(signer.path)", "code": answer.rawValue]
    }

    /// Who the approval card says asked: the kernel's peer process, inside cmux or outside it.
    nonisolated static func requester(_ process: ControlCallerProcess?) -> RemoteLayerApprovalRequester {
        guard let process else { return .outsideCmux("an unknown program") }
        return process.insideCmux ? .insideCmux(process.name) : .outsideCmux(process.name)
    }

    /// The admitted helper's tab, opened on the main actor: one tab per call.
    private static func opened(_ open: @MainActor @Sendable ([String: Any], RemoteLayerHelperSource?) -> [String: Any], _ call: ControlCall,
                               _ source: RemoteLayerHelperSource?) -> JSONValue {
        reply(open(call.params.mapValues(\.foundationObject), source))
    }

    private static func tab(_ call: ControlCall, _ body: @MainActor (String) -> [String: Any]) -> [String: Any] {
        guard let tab = call.params["tab"]?.stringValue else { return ["error": "pass tab"] }
        return body(tab)
    }

    nonisolated static func reply(_ object: [String: Any]) -> JSONValue { JSONValue(foundation: object) ?? .null }
}
