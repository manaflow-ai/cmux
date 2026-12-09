public import AppKit
public import CmuxNextActions
public import CmuxNextCloud
public import CmuxNextDesign
public import Foundation

/// Move to <machine>'s choices (`agent.moveToMachine`), out of the App: the options a run names, and the question a
/// running turn or uncommitted work asks first (Move after this turn or Move now; carry the changes).
extension SSHChatMoveStrings {
    /// The options `invocation` names (`afterTurn`, `interrupt`, `carryChanges`, `leaveDirty`, `dryRun`).
    public static func options(_ invocation: ActionInvocation) -> CloudMoveTargetRules.MoveOptions {
        CloudMoveTargetRules.MoveOptions(
            afterTurn: invocation["afterTurn"]?.boolValue == true, interrupt: invocation["interrupt"]?.boolValue == true,
            carryChanges: invocation["carryChanges"]?.boolValue == true, leaveDirty: invocation["leaveDirty"]?.boolValue == true,
            dryRun: invocation["dryRun"]?.boolValue == true)
    }

    /// The question before a move that would cut a running turn (`running`) or leave uncommitted work (`dirty`).
    public static func confirm(running: Bool, dirty: Bool?) -> CmuxDialogSpec {
        let buttons: [CmuxDialogButton] = running
            ? [.cancel(), .init(id: "now", title: moveNow, key: "m"), .init(id: "after", title: afterTurn, role: .default)]
            : [.cancel(), .init(id: "carry", title: carryChanges, role: .default)]
        return CmuxDialogSpec(title: moveTitle, lines: [dirty == true ? Self.dirty : Self.running], buttons: buttons, identifier: "chat.move.confirm")
    }

    /// The options the person's `answer` to ``confirm(running:dirty:)`` moves with; nil when they cancelled.
    public static func options(_ options: CloudMoveTargetRules.MoveOptions, answer: CmuxDialogAnswer, dirty: Bool?) -> CloudMoveTargetRules.MoveOptions? {
        guard !answer.isCancel, !answer.isDismissal else { return nil }
        var confirmed = options
        confirmed.afterTurn = answer.button == "after"
        confirmed.interrupt = answer.button == "now"
        confirmed.carryChanges = dirty == true && !confirmed.leaveDirty
        return confirmed
    }

    /// The palette's machines for `chat` (no target named): the daemon's own list (`_acpmux/move_targets`, which `ask`
    /// calls with its params), the ones a move would refuse left out; nil when the daemon did not answer.
    public static func choices(_ chat: CloudMoveTargetRules.Chat, peers: [CloudMoveTargetRules.Peer],
                               ask: ([String: any Sendable]) async throws -> Data) async -> [ActionEnumCase]? {
        var params: [String: any Sendable] = [:]
        if case .success(let call) = CloudMoveTargetRules().sshMove(chat, to: "auto", peers: peers), let source = call.source { params["source"] = source }
        guard let data = try? await ask(params), let reply = await CloudMoveTargetRules().paletteReply(data) else { return nil }
        return reply.targets.filter { $0.reason == nil }.map { ActionEnumCase(value: $0.id, title: $0.label, subtitle: $0.status) }
    }
}

extension SSHChatMoveStrings {
    /// Move to <machine> for a chat of this Mac, through acpmux's one move broker (`_acpmux/place_set`, RFD 0271): a
    /// durable intent, one holder named by the move's epoch, the transcript's `moved` divider, and a running turn
    /// paused at its next tool call and continued there (Leo, 2026-12-09: "as if a session in progress just had an
    /// extra long tool call response"). It follows `_acpmux/place_get` until the move lands or says why it did not.
    /// A chat that runs on another machine moves from there (`fallback`, `acpmux session move --from`).
    public static func placeMove(_ chat: CloudMoveTargetRules.Chat, to target: String?, peers: [CloudMoveTargetRules.Peer],
                                 call: @Sendable (String, [String: any Sendable]) async throws -> Data,
                                 fallback: () async -> CloudMoveTargetRules.MoveResult) async -> CloudMoveTargetRules.MoveResult {
        guard let target, case .success(let plan) = CloudMoveTargetRules().sshMove(chat, to: target, peers: peers), plan.source == nil,
              let flag = plan.args.firstIndex(of: "--machine"), flag + 1 < plan.args.count, let session = chat.session
        else { return await fallback() }
        let machine = plan.args[flag + 1]
        func state(_ data: Data) -> (state: String, reason: String?) {
            let row = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            return (row?["state"] as? String ?? "", row?["reason"] as? String)
        }
        do {
            let placed = state(try await call("_acpmux/place_set", ["sessionId": session, "confirm": true,
                                                                    "place": ["mode": "machine", "machine": machine] as [String: any Sendable]]))
            if placed.state == "refused" { return .failed(placed.reason ?? failed) }
            for _ in 0 ..< 1800 {
                let now = state(try await call("_acpmux/place_get", ["sessionId": session]))
                if now.state == "moving" || now.state == "afterTurn" {
                    try await Task.sleep(for: .milliseconds(500))
                    continue
                }
                if let reason = now.reason { return .failed(reason) }
                return .moved(session: plan.moved)
            }
        } catch {}
        return .failed(failed)
    }
}

/// A lone chat's sidebar row's Move to <machine> (Leo, 2026-12-08: "do we want to eb able to do mac to mac transfers?"):
/// one catalog row of `action` per place, on the chat's tab `tab` of `machine`; nil when there is nowhere to go.
@MainActor public struct ChatMoveMenu {
    public init() {}
    public static func item(_ registry: ActionRegistry, action: ActionID, tab: String, machine: String, rows: [(id: String, label: String)]) -> NSMenuItem? {
        guard !rows.isEmpty, let parent = registry.makeMenuItem(for: action) else { return nil }
        let menu = NSMenu()
        for row in rows {
            registry.makeContextMenuItem(for: action, in: .workspaceRow, target: ActionTargetRef(kind: .tab, id: tab),
                                         arguments: ["machine": .string(row.id)], title: row.label).map(menu.addItem)
        }
        registry.scopeMenuAction(menu, action: action, toMachine: machine)
        (parent.action, parent.representedObject, parent.submenu) = (nil, nil, menu)
        return parent
    }
}
