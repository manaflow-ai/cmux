import CmuxNextControl
import CmuxNextSettings
import Foundation

/// The control socket's sidebar helper methods (PROTOCOL.md, "A helper as the left sidebar"): which helper app draws
/// the left sidebar from the Chief entry down to the last workspace row.
///
/// SECURITY: a sidebar helper is admitted as every helper is. `remoteLayer.sidebar.set` adds nothing and trusts
/// nothing by itself: code the person has not added is asked about on cmux's approval card, which names the program
/// that asked from the kernel's peer pid, and waits for their click; each start then checks the code against the list
/// again, and a new build runs in Preview. `remoteLayer.sidebar.clear` only gives the sidebar back to cmux, so it asks
/// nothing and always answers.
extension RemoteLayerControlMethods {
    static func sidebarMethods(_ panes: RemoteLayerPanes, appBundle: URL,
                               caller: @escaping @Sendable (ControlCall) async -> ControlCallerProcess?) -> [ControlMethod] {
        [
            .async("remoteLayer.sidebar.set") { call in
                try await setSidebar(panes, helper: call.params["helper"]?.stringValue, sample: call.params["sample"]?.boolValue == true,
                                     appBundle: appBundle, asker: await caller(call))
            }.withDeadline(.fixed(personWait)),
            .async("remoteLayer.sidebar.clear") { _ in try await clearSidebar(panes) },
            .mainActor("remoteLayer.sidebar.state") { _ in .value(try answer(panes.sidebar.state())) },
        ]
    }

    /// `remoteLayer.sidebar.set`: `helper` (a path, or an added helper's id or name) or the DEV sample draws the sidebar
    /// from now on. Code the person has not added waits for their answer on the card; unsigned code is refused. An
    /// added helper whose code is not sealed is not asked about here: each window's start is, on the sidebar's notice.
    static func setSidebar(_ panes: RemoteLayerPanes, helper: String?, sample: Bool, appBundle: URL, asker: ControlCallerProcess?) async throws -> JSONValue {
        let path: String
        if sample {
            path = RemoteLayerPanes.sample(in: appBundle).path
        } else if let helper, !helper.isEmpty {
            if let added = RemoteLayerHelperApprovals.find(helper, in: await panes.approvals.all()) {
                path = added.path
            } else if helper.contains("/") {
                path = (helper as NSString).expandingTildeInPath
            } else {
                return try answer(["error": "no added helper \(helper)", "code": "not_found"])
            }
        } else {
            return try answer(["error": "pass helper or sample", "code": "invalid_params"])
        }
        let check = await panes.check(path: path)
        guard let signer = check.signer else { return try answer(["error": check.problem ?? "not signed", "code": "not_signed"]) }
        if !check.isAdded, !check.changed {
            let said = await panes.ask(signer, changed: false, requester: requester(asker))
            if said != .added { return try answer(refusal(said, path: signer.path)) }
        }
        try await write(panes, RemoteLayerSidebarHelpers.setting(for: path))
        return try answer(["sidebar": path, "name": RemoteLayerHelperSource.launch(path: path, arguments: []).displayName])
    }

    /// `remoteLayer.sidebar.clear`: cmux's own sidebar from now on; the helper's processes are asked to quit.
    static func clearSidebar(_ panes: RemoteLayerPanes) async throws -> JSONValue {
        // An extension's workspace list (`cmux.sidebar/1`) named in the same setting is not a helper: it stays.
        if panes.sidebar.chosenPath != nil { try await write(panes, nil) }
        return try answer(["sidebar": NSNull()])
    }

    private static func write(_ panes: RemoteLayerPanes, _ value: String?) async throws {
        guard let write = panes.sidebar.write else { throw ControlError(code: "unavailable", message: "cmux's settings are not ready yet", data: .null) }
        do { try await write(value, .caller("cli")) } catch {
            throw ControlError(code: "settings", message: "could not write sidebar.workspaceListApp: \(error)", data: .null)
        }
    }
}
