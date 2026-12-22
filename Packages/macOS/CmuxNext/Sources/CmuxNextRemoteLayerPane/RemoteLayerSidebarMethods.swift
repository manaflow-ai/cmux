import CmuxNextControl
import CmuxNextSettings
import Foundation

/// The control socket's sidebar helper methods (PROTOCOL.md, "A helper as the left sidebar"): which helper app draws
/// the left sidebar from the Chief entry down to the last workspace row.
///
/// SECURITY: a sidebar helper is admitted as every helper is. `remoteLayer.sidebar.set` adds nothing and trusts
/// nothing by itself: code the person has not added is asked about on cmux's approval card, which names the program
/// that asked from the kernel's peer pid, and waits for their click; each start then checks the code against the list
/// again. A new build of an added helper does not draw the sidebar until the person said to use it: a build in Preview
/// gets none of their input, so they could not switch workspaces on it. `remoteLayer.sidebar.clear` only gives the sidebar back to cmux, so it asks
/// nothing and always answers.
extension RemoteLayerControlMethods {
    static func sidebarMethods(_ panes: RemoteLayerPanes, appBundle: URL, helpersFolder: URL?,
                               caller: @escaping @Sendable (ControlCall) async -> ControlCallerProcess?) -> [ControlMethod] {
        [
            .async("remoteLayer.sidebar.set") { call in
                try await setSidebar(panes, helper: call.params["helper"]?.stringValue, sample: call.params["sample"]?.boolValue == true,
                                     appBundle: appBundle, helpersFolder: helpersFolder, asker: await caller(call))
            }.withDeadline(.fixed(personWait)),
            .async("remoteLayer.sidebar.clear") { _ in try await clearSidebar(panes) },
            .mainActor("remoteLayer.sidebar.state") { _ in .value(try answer(panes.sidebar.state())) },
        ]
    }

    /// `remoteLayer.sidebar.set`: `helper` (a path, or what ``RemoteLayerPanes/source(helper:approvals:appBundle:arguments:helpersFolder:)``
    /// opens by id or name) or the sample draws the sidebar from now on. Code the person has not added, and a build
    /// they have not said to use, wait for their answer on the card; unsigned code is refused. An added helper whose
    /// code is not sealed is not asked about here: its start is, on the sidebar's notice.
    static func setSidebar(_ panes: RemoteLayerPanes, helper: String?, sample: Bool, appBundle: URL, helpersFolder: URL? = nil,
                           asker: ControlCallerProcess?) async throws -> JSONValue {
        let path: String
        if sample {
            path = RemoteLayerPanes.sample(in: appBundle).path
        } else if let helper, !helper.isEmpty {
            if case .launch(let named, _)? = await RemoteLayerPanes.source(helper: helper, approvals: panes.approvals, appBundle: appBundle,
                                                                           helpersFolder: helpersFolder) {
                path = named
            } else if helper.contains("/") {
                path = (helper as NSString).expandingTildeInPath
            } else {
                return try answer(["error": "no helper \(helper)", "code": "not_found"])
            }
        } else {
            return try answer(["error": "pass helper or sample", "code": "invalid_params"])
        }
        let check = await panes.check(path: path)
        if let refusal = check.sourceRefusal { return try answer(refusal) }
        guard let signer = check.signer else { return try answer(["error": check.problem ?? "not signed", "code": "not_signed"]) }
        if !check.isAdded {
            let said = await panes.ask(signer, changed: check.changed, requester: requester(asker))
            if said != .added { return try answer(refusal(said, path: signer.path)) }
            await panes.accepted(signer)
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
