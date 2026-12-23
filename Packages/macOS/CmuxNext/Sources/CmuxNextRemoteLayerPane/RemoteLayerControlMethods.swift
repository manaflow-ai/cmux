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
/// input reaches, until they click Use This Build on it. `remoteLayer.shot` and `remoteLayer.tree` give a pane's
/// picture and its accessibility tree, another app's content and what the person typed into it, only to cmux's own
/// code and programs started inside cmux (``readsPictures(_:_:)``).
public struct RemoteLayerControlMethods {
    public init() {}
    /// How long `remoteLayer.open` and `remoteLayer.helpers.add` may wait for the person's answer on the card, as an
    /// action that waits for a person (`ActionDescriptor.personDeadline`); the card gives up first
    /// (``RemoteLayerApprovalPrompt/lifetime``), so the caller always hears its answer.
    public static let personWait: Duration = .seconds(200)

    /// Opens an admitted helper that fills a row of its own: its source, whether to show it, and the person's word.
    public typealias OpenWindow = @MainActor @Sendable (RemoteLayerHelperSource, Bool, RemoteLayerHelperSigner?) async -> [String: Any]

    /// `caller`: the process on a call's connection. `hasPane`: whether a workspace has the `pane` an open
    /// names. `open`: opens an admitted helper's tab where the App puts tabs. `openWindow`: opens one as a row of its
    /// own that it fills (`fullWindow`), shown when the flag says so.
    /// `helpersFolder`: the folder whose helpers are listed and opened by name (``RemoteLayerPanes/helpersFolder(build:applicationSupport:)``).
    public static func make(_ panes: RemoteLayerPanes, appBundle: URL, helpersFolder: URL? = nil, caller: @escaping @Sendable (ControlCall) async -> ControlCallerProcess?,
                            hasPane: @escaping @MainActor @Sendable (String) -> Bool = { _ in true },
                            openWindow: @escaping OpenWindow = { _, _, _ in ["error": "this cmux has no windows", "code": "unsupported"] },
                            open: @escaping @MainActor @Sendable ([String: Any], RemoteLayerHelperSource?) -> [String: Any]) -> [ControlMethod] {
        var methods: [ControlMethod] = [
            .async("remoteLayer.open") { call in
                let params = call.params.mapValues(\.foundationObject)
                let source: RemoteLayerHelperSource?
                if let helper = params["helper"] as? String {
                    // A helper by name (Settings > Helper Apps, the palette's Open Helper…): the sample or an added
                    // one. Its admission below is the same as its path's.
                    let arguments = (params["args"] as? [Any])?.compactMap { $0 as? String } ?? []
                    guard let named = await RemoteLayerPanes.source(helper: helper, approvals: panes.approvals, appBundle: appBundle,
                                                                    arguments: arguments, helpersFolder: helpersFolder)
                    else { return try answer(["error": "no helper \(helper)", "code": "not_found"]) }
                    source = named
                } else {
                    do { source = try RemoteLayerPanes.source(params, appBundle: appBundle) } catch { return try answer(["error": "\(error)"]) }
                }
                let fullWindow = call.params["fullWindow"]?.boolValue == true
                if fullWindow, let refusal = windowRefusal(pane: call.params["pane"]?.stringValue, source) { return try answer(refusal) }
                // Before the card: the person is not asked about a tab with no place now (a `pane` no workspace has).
                try await placed(hasPane, call)
                var admitted = Admission()
                if let source { admitted = await admission(source, panes: panes, asker: await caller(call)) }
                if let refusal = admitted.refusal { return try answer(refusal) }
                // The person's word on the card, for one start of an added helper whose code is not sealed: the tab
                // this call opens carries it, no other.
                let once = admitted.once
                if fullWindow, let source { return try await openedWindow(openWindow, call, source, once) }
                return try await opened({ params, source in panes.opening(once: once) { open(params, source) } }, call, source)
            }.withDeadline(.fixed(personWait)),
            .async("remoteLayer.helpers.add") { call in
                guard let path = call.params["path"]?.stringValue else { return try answer(["error": "pass path", "code": "invalid_params"]) }
                let check = await panes.check(path: path)
                if let refusal = check.sourceRefusal { return try answer(refusal.merging(["added": false]) { $1 }) }
                guard let signer = check.signer else { return try answer(["error": check.problem ?? "not signed", "added": false]) }
                if check.isAdded { return try answer(["added": true, "already": true]) }
                let asker = requester(await caller(call))
                let said = await panes.ask(signer, changed: check.changed, requester: asker)
                if said != .added { return try answer(refusal(said, path: signer.path, asker: asker).merging(["added": false]) { $1 }) }
                return try answer(["added": true, "answer": said.rawValue])
            }.withDeadline(.fixed(personWait)),
            .async("remoteLayer.helpers.list") { _ in
                try answer(["helpers": await panes.approvals.all().map(RemoteLayerHelperApprovals.json)])
            },
            // The helpers `remoteLayer.open {helper}` opens by name: the sample this build carries, then the added ones.
            .async("remoteLayer.helpers.openable") { _ in
                try answer(["helpers": await RemoteLayerPanes.openable(panes.approvals, appBundle: appBundle, helpersFolder: helpersFolder, badges: await badges(panes))])
            },
            // The helpers folder's path, made when missing (empty: cmux never puts a helper in it). Shows nothing:
            // Settings' Show Helpers Folder reveals it on the person's click.
            .async("remoteLayer.helpers.folder") { _ in
                guard let helpersFolder else { return try answer(["error": "this build has no helpers folder", "code": "not_found"]) }
                do {
                    try await RemoteLayerPanes.makeHelpersFolder(helpersFolder)
                } catch { return try answer(["error": "\(error)"]) }
                return try answer(["path": helpersFolder.path])
            },
            .async("remoteLayer.helpers.remove") { call in
                guard let query = call.params["helper"]?.stringValue else { return try answer(["error": "pass helper", "code": "invalid_params"]) }
                // What it saved stays unless the person said to delete it, on their click in Settings: no program's word
                // deletes a person's data.
                let deletes = call.params["data"]?.stringValue == "delete"
                guard !deletes || deletesData(call) else { return try answer(onlyPersonDeletesData) }
                return try await remove(panes, query, deletingData: deletes)
            }.withDeadline(.fixed(.seconds(30))), // the daemon is asked again while it restarts
            // Reads, or sets, what an added helper may use of cmux itself. Lowering asks nothing; raising asks the
            // person on the card and waits for their click, whoever calls (a helper with access too).
            .async("remoteLayer.helpers.access") { call in
                guard let query = call.params["helper"]?.stringValue else { return try answer(["error": "pass helper", "code": "invalid_params"]) }
                guard let word = call.params["access"]?.stringValue else {
                    return try await access(panes, query, to: nil, read: true, requester: .cmuxTerminal)
                }
                guard word == "none" || ControlHelperAccess(rawValue: word) != nil else {
                    return try answer(["error": "access is none, see or control", "code": "invalid_params"])
                }
                return try await access(panes, query, to: ControlHelperAccess(rawValue: word), requester: requester(await caller(call)))
            }.withDeadline(.fixed(personWait)),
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
            }.withDeadline(.fixed(checkWait)),
            .async("remoteLayer.helpers.doctor") { call in
                guard let query = call.params["helper"]?.stringValue, !query.isEmpty else {
                    return try answer(["error": "pass path or helper name", "code": "invalid_params"])
                }
                return try answer(await RemoteLayerHelperDoctor(panes: panes, appBundle: appBundle).run(query).json)
            }.withDeadline(.fixed(.seconds(40))),
            .mainActor("remoteLayer.state") { call in .value(try answer(panes.state(tab: call.params["tab"]?.stringValue))) },
            // A pane's tree holds another app's words and, as each text field's value, what the person typed in it:
            // read by whom the picture is, no one else.
            .async("remoteLayer.tree") { call in
                guard readsPictures(call.connection, await caller(call)) else { return try answer(treeOutsideCmux) }
                return try await tree(panes, call)
            },
            // A pane's picture is another app's content: only cmux's own code and programs inside cmux get it.
            .async("remoteLayer.shot") { call in
                guard readsPictures(call.connection, await caller(call)) else { return try answer(outsideCmux) }
                guard let tab = call.params["tab"]?.stringValue else { return try answer(["error": "pass tab", "code": "invalid_params"]) }
                return try await shot(panes, tab: tab)
            }.withDeadline(.fixed(shotWait)),
            .mainActor("remoteLayer.restart") { call in .value(try answer(tab(call, panes.restart(tab:)))) },
            // Quits the tab's helper and leaves the tab, which offers to start it again (`cmux tab <store_tab> close` closes it).
            .mainActor("remoteLayer.quit") { call in .value(try answer(tab(call, panes.quit(tab:)))) },
        ]
        #if DEBUG
        methods.append(.mainActor("debug.remote_layer") { call in .value(try answer(panes.debug(call.params.mapValues(\.foundationObject)))) })
        #endif
        return methods
    }

    /// How long `remoteLayer.helpers.check` may take: a strict check of a signed app hashes every file of its bundle,
    /// and a socket's check waits for the helper's own answer, both well past the control plane's 2 seconds (a check
    /// of a built helper app answered "did not finish within 1904 ms", 2026-12-19). Under the 45 seconds `cmux helper
    /// check` waits, so the caller hears cmux's answer, never its own timeout.
    public static let checkWait: Duration = .seconds(40)

    /// How long `remoteLayer.shot` may take: the helper's 2 seconds to answer, then cmux's encoding of the picture.
    static let shotWait: Duration = .seconds(10)

    /// Whether a call may read a pane's picture: cmux's own code (a call from inside the app), or a program the kernel
    /// says started inside cmux (``ControlCallerProcess/insideCmux``: from the app or a terminal, and from no helper). A
    /// program outside cmux, or one cmux cannot see, never gets another app's picture.
    nonisolated static func readsPictures(_ connection: ControlConnectionID, _ process: ControlCallerProcess?) -> Bool {
        connection == .inProcess || process?.insideCmux == true
    }

    /// Whether a call may delete what a helper saved: Settings' own, for the person's click (``SettingsHelperApps``).
    nonisolated static func deletesData(_ call: ControlCall) -> Bool {
        call.connection == .inProcess && call.request.callerApp == nil && call.params["origin"]?.stringValue == "user"
    }

    /// The refusal any other caller gets.
    nonisolated static var onlyPersonDeletesData: [String: Any] {
        ["error": "only a person deletes what a helper saved: Settings > Extensions > Helper Apps, Remove", "code": "person_only"]
    }

    /// The refusal a caller outside cmux gets from `remoteLayer.shot`.
    nonisolated static var outsideCmux: [String: Any] {
        ["error": "cmux shows a pane's picture only to programs started inside cmux: run `cmux helper shot` from a cmux terminal",
         "code": "outside_cmux"]
    }

    /// The refusal a caller outside cmux gets from `remoteLayer.tree`.
    nonisolated static var treeOutsideCmux: [String: Any] {
        ["error": "cmux shows a pane's accessibility tree, which holds what is typed in the pane, only to programs started inside "
            + "cmux: run `cmux helper tree` from a cmux terminal",
         "code": "outside_cmux"]
    }

    /// The helpers' badges per path, read on the main actor, where the panes are.
    @MainActor static func badges(_ panes: RemoteLayerPanes) -> [String: Int] { panes.badges.byPath }

    /// `remoteLayer.tree`'s reply, made on the main actor, where the panes are.
    @MainActor static func tree(_ panes: RemoteLayerPanes, _ call: ControlCall) throws -> JSONValue {
        try answer(tab(call, panes.tree(tab:)))
    }

    /// `remoteLayer.shot`'s reply, made on the main actor, where the panes are.
    static func shot(_ panes: RemoteLayerPanes, tab: String) async throws -> JSONValue {
        try answer(await panes.shot(tab: tab))
    }

    /// `remoteLayer.helpers.access`'s reply, made on the main actor, where the panes are.
    static func access(_ panes: RemoteLayerPanes, _ query: String, to wanted: ControlHelperAccess?, read: Bool = false,
                       requester: RemoteLayerApprovalRequester) async throws -> JSONValue {
        try answer(await panes.setAccess(query, to: wanted, read: read, requester: requester))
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
        // Open a pane for the refusal. The launcher enforces the policy again before any code can run.
        if check.sourceRefusal != nil { return Admission() }
        let who = requester(asker)
        if let signer = check.signer, check.asksEachStart {
            let answer = await panes.askOnce(signer, requester: who, access: check.grantedAccess)
            return answer == .added ? Admission(once: signer) : Admission(refusal: refusal(answer, path: signer.path, once: true, asker: who))
        }
        if check.isAdded || check.changed { return Admission() }
        guard let signer = check.signer else { return Admission(refusal: ["error": check.problem ?? "not signed", "code": "not_signed"]) }
        let answer = await panes.ask(signer, changed: check.changed, requester: who)
        return answer == .added ? Admission(once: signer) : Admission(refusal: refusal(answer, path: signer.path, asker: who))
    }

    /// The reply for a question the person did not answer with Add: what happened, and its code (`declined`, a repeat
    /// of a decline too, `timed_out`, or `withdrawn`). `once`: the question was whether to show an added helper this one
    /// time. `asker`: who asked; a repeat of a decline says why cmux did not ask again and how the person is asked again.
    nonisolated static func refusal(_ answer: RemoteLayerApprovalAnswer, path: String, once: Bool = false,
                                    asker: RemoteLayerApprovalRequester? = nil) -> [String: Any] {
        let message = switch answer {
        case .added, .declined: once ? "the person declined to show \(path) this time" : "the person declined to add \(path)"
        case .declinedRecently: asker == .cmuxTerminal
            ? "you declined \(path) at cmux's card less than 2 minutes ago, so cmux did not ask again; run this again after that"
            : "the person declined \(path) less than 2 minutes ago, so cmux did not ask again (a program that repeats a declined "
                + "question gets no card). cmux asks again after those 2 minutes, or at once when the person runs this command "
                + "themself at a cmux terminal's prompt"
        case .timedOut: once ? "the person did not answer; \(path) is not shown" : "the person did not answer; \(path) is not added"
        case .withdrawn: once ? "the request ended before the person answered; \(path) is not shown"
            : "the request ended before the person answered; \(path) is not added"
        }
        return ["error": message, "code": answer.code]
    }

    /// Who the approval card says asked: the kernel's peer process, inside cmux or outside it.
    nonisolated static func requester(_ process: ControlCallerProcess?) -> RemoteLayerApprovalRequester {
        guard let process else { return .outsideCmux("an unknown program") }
        guard let name = process.name else { return process.insideCmux ? .cmuxTerminal : .outsideCmux("an unknown program") }
        return process.insideCmux ? .insideCmux(name) : .outsideCmux(name)
    }

    @MainActor
    private static func remove(_ panes: RemoteLayerPanes, _ helper: String, deletingData: Bool) async throws -> JSONValue {
        try answer(await panes.removeHelper(helper, deletingData: deletingData))
    }

    /// The refusal of an open with no pane for its tab: the one `key` names (no workspace has it), or none at all.
    public static func noPane(_ key: String?) -> [String: Any] {
        key.map { ["error": "no pane \($0)", "code": "not_found"] } ?? ["error": "no pane"]
    }

    /// The reply of an open whose tab went into a pane of a workspace no window shows: the tab is there, unselected, and
    /// `parked` says a `focus` the caller asked for moved nothing (the person's window stays on its workspace).
    public static func parked(_ tab: String) -> [String: Any] { ["tab": tab, "parked": true] }

    /// Refuses an open whose `pane` no workspace has.
    static func placed(_ hasPane: @MainActor @Sendable (String) -> Bool, _ call: ControlCall) throws {
        guard let pane = call.params["pane"]?.stringValue, !hasPane(pane) else { return }
        _ = try answer(noPane(pane))
    }

    /// The admitted helper's tab, opened on the main actor: one tab per call.
    private static func opened(_ open: @MainActor @Sendable ([String: Any], RemoteLayerHelperSource?) -> [String: Any], _ call: ControlCall,
                               _ source: RemoteLayerHelperSource?) throws -> JSONValue {
        try answer(open(call.params.mapValues(\.foundationObject), source))
    }

    /// Why an open cannot fill a window: it names a pane, which a row of its own does not go in, or no helper.
    nonisolated static func windowRefusal(pane: String?, _ source: RemoteLayerHelperSource?) -> [String: Any]? {
        if pane != nil { return ["error": "a full-window helper takes no pane", "code": "invalid_params"] }
        return source == nil ? ["error": "a full window needs a helper", "code": "invalid_params"] : nil
    }

    /// The admitted helper's row, opened on the main actor.
    private static func openedWindow(_ open: OpenWindow, _ call: ControlCall, _ source: RemoteLayerHelperSource,
                                     _ once: RemoteLayerHelperSigner?) async throws -> JSONValue {
        try answer(await open(source, call.params["focus"]?.boolValue == true, once))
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
