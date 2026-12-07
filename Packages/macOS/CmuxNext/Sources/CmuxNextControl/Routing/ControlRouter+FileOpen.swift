public import CmuxNextSettings
import Foundation

/// `file.open` (`cmux open <file>...`, cx-bmie): opens each file through the
/// app's `file.open` action (the path the palette, the File menu and `cmux
/// file open --path` take), in the pane of the caller's terminal, so a file
/// shows in the file, Markdown or image page that fits it.
///
/// Params:
/// - `paths` (array of absolute paths) or `path` (one): the files, opened in
///   order. The CLI makes a relative path absolute against its own working
///   directory before it sends it.
/// - `where`: `tab` (default) or `editor` (the text editor app), as the action.
/// - `as_text` (default false, `cmux open --as-text`): HTML, SVG or Markdown opens as its source
///   in the code editor (the action's `asText`, u18462).
/// - `workspace_id`, `terminal_id`: placement as `browser.open_split`: the
///   named workspace, else the caller's terminal pane, else the focused pane,
///   else the workspace under a page the window shows.
/// - `focus` (default false), `idempotency_key`, `origin`: as `action.run`;
///   each path's run gets the key with `.<index>`. `after`: the read barrier.
///   The reply's `background` is true when the open could not change the view
///   (no `focus`): the tabs exist, unselected. The CLI sends `focus` true for a
///   person in a terminal, false for an agent or a script.
///
/// The name is cmux's v1 method, which the CLI's `open` verb sends.
struct FileOpenRun {
    /// Each path waits for its run; a reveal never waits on top.
    static let limit: Duration = .seconds(20)

    static func method(router: ControlRouter) -> ControlMethod {
        .async("file.open") { [weak router] call in
            guard let router else { throw ControlRouter.stopped }
            return try await FileOpenRun(router: router).run(call)
        }.claimingProgress().withLimit { _, _ in limit }
    }

    let router: ControlRouter

    func run(_ call: ControlCall) async throws -> JSONValue {
        let request = try FileOpenRequest(call.params, method: call.method)
        let topology = call.snapshot.topology
        let placement = try BrowserOpenSplitPlacement.resolve(workspaceID: request.workspaceID, agentSession: nil,
                                                              terminalID: request.terminalID, in: topology, method: call.method)
        // An agent's file with no pane of its own opens at its own place (ControlCallerLocation: its
        // chat's pane, else its session's workspace), never in the focused pane, Home; the reply says so.
        let agent = placement.targetTab == nil ? try Self.agentPane(call, topology: topology) : nil
        // `file.open` takes a pane: the agent's, the pane of the placement's tab, else the action's own focused pane.
        let paneID = agent ?? placement.targetTab.flatMap { topology.tab(id: $0)?.pane.id }
        var opened: [JSONValue] = []
        for (index, path) in request.paths.enumerated() {
            var args: [String: JSONValue] = ["path": .string(path)]
            if let place = request.place { args["where"] = .string(place) }
            if request.asText { args["asText"] = true }
            var params: [String: JSONValue] = ["action": "file.open", "args": .object(args), "wait": true, "focus": .bool(request.focus)]
            if let paneID { params["target"] = .string("pane:" + paneID) }
            // The agent that asked rides along: its chat becomes the file's opener, so a quote or an
            // annotation from the file's viewer goes back to it (ChatQuoteOpeners).
            if let caller = call.params["caller"], !caller.isNull { params["caller"] = caller }
            if let origin = request.origin { params["origin"] = .string(origin) }
            if let key = request.idempotencyKey { params["idempotency_key"] = .string("\(key).\(index)") }
            // The first run claims the call's progress; the rest run against the current snapshot.
            var snapshot = call.snapshot
            if index > 0 { snapshot = await router.snapshots.fresh() }
            let ran = try await router.runAction(ControlCall(request: ControlRequest(id: call.request.id, method: "action.run", params: params),
                                                             snapshot: snapshot, connection: call.connection,
                                                             deadline: call.deadline, progress: call.progress, engineStartMark: call.engineStartMark))
            opened.append(["path": .string(path), "replayed": ran["replayed"] ?? false])
        }
        var reply: [String: JSONValue] = ["opened": .array(opened), "placement": .string(agent != nil ? "caller" : placement.kind.rawValue)]
        if let paneID { reply["pane_id"] = .string(paneID) }
        // Without `focus` the run may not change the view (ActionRunScope): each tab opens unselected and
        // the window keeps what it showed. The reply says so, so "opened" is never read as "on screen"
        // (cmux-lawrence-2, 2026-12-02: an agent's `cmux open` made a tab nobody saw; `--focus true` shows it).
        reply["background"] = .bool(!request.focus)
        return .object(reply)
    }

    /// The pane an agent caller's file opens in, nil for a request with no agent caller (a terminal's,
    /// a Chief turn's, a person's). An agent the topology does not place is `caller_unavailable`.
    static func agentPane(_ call: ControlCall, topology: ControlTopology) throws -> String? {
        guard let caller = try ControlCaller(call.params), caller.agentSession != nil, !caller.homeChat else { return nil }
        guard let location = ControlCallerLocation.resolve(caller, in: topology) else { throw BrowserCallerTarget.missingCaller(caller) }
        return location.pane.id
    }
}

/// The checked params of one `file.open`.
struct FileOpenRequest: Sendable, Equatable {
    static let parameters: Set<String> = ["paths", "path", "where", "as_text", "workspace_id", "terminal_id", "caller", "focus",
                                          "idempotency_key", "origin", "after"]

    var paths: [String]
    var place: String?
    /// Open as Text: a page cmux renders opens as its source (`as_text`).
    var asText: Bool
    var workspaceID: String?
    var terminalID: String?
    var focus: Bool
    var idempotencyKey: String?
    var origin: String?

    init(_ params: [String: JSONValue], method: String) throws {
        if let unknown = params.keys.sorted().first(where: { !Self.parameters.contains($0) }) {
            throw ControlError.invalidParams(ControlStrings.format("control.error.unknownParam", "%1$@ does not take params.%2$@", method, unknown))
        }
        var paths: [String] = []
        switch params["paths"] {
        case nil, .null: break
        case .array(let items):
            for item in items {
                guard let path = item.stringValue, !path.isEmpty else {
                    throw ControlError.invalidParams(ControlStrings.format("control.error.mustBeString", "%@ must be a string", "paths[]"))
                }
                paths.append(path)
            }
        default:
            throw ControlError.invalidParams(ControlStrings.format("control.error.mustBeString", "%@ must be a string", "paths[]"))
        }
        if let path = try Self.string(params, "path") { paths.append(path) }
        guard !paths.isEmpty else {
            throw ControlError.invalidParams(ControlStrings.format("control.error.missingParam", "%1$@ requires params.%2$@", method, "paths"))
        }
        self.paths = paths
        place = try Self.string(params, "where")
        workspaceID = try Self.string(params, "workspace_id")
        terminalID = try Self.string(params, "terminal_id")
        focus = try Self.flag(params, "focus")
        asText = try Self.flag(params, "as_text")
        idempotencyKey = try ControlRouter.idempotencyKey(params)
        origin = try Self.string(params, "origin")
    }

    private static func flag(_ params: [String: JSONValue], _ name: String) throws -> Bool {
        guard let value = params[name], !value.isNull else { return false }
        guard let flag = value.boolValue else {
            throw ControlError.invalidParams(ControlStrings.format("control.error.boolShape", "%@ must be true or false", name))
        }
        return flag
    }

    private static func string(_ params: [String: JSONValue], _ name: String) throws -> String? {
        guard let value = params[name], !value.isNull else { return nil }
        guard let text = value.stringValue else {
            throw ControlError.invalidParams(ControlStrings.format("control.error.mustBeString", "%@ must be a string", name))
        }
        return text.isEmpty ? nil : text
    }
}
