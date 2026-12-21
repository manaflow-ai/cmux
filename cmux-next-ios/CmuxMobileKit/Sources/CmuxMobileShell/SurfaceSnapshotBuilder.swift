import CmuxMobileFeed
import CmuxMobileModel
import CmuxMobileSurfaces
import Foundation

/// What the app knows of its agents, read off its stores at one moment, for the glanceable
/// surfaces (the Live Activity). Plain values: `SurfaceSnapshotBuilder` maps them (pure, tested).
struct SurfaceSnapshotInput {
    /// The main Chief on a Mac, when it runs a task or waits on the person.
    struct ChiefTask: Equatable {
        var macID: String
        var working: Bool
        var needsYou: Bool
        /// Its current step ("Triaging 4 new GitHub issues").
        var step: String?
        var since: Date?
    }

    var now: Date
    var signedIn: Bool
    /// The phone has no network: what the stores hold is the last seen.
    var offline: Bool
    /// Settings → Notifications → Show previews.
    var previews: Bool
    var macs: [MacDevice]
    var workspaces: [Workspace]
    var feed: [FeedItem]
    var chief: ChiefTask?
    /// When each agent (`SurfaceAgent.id`) was first seen at work: the island's timer counts from it.
    var workingSince: [String: Date] = [:]
}

/// Maps the app's stores to a `SurfaceSnapshot` (every Mac by `macKey`, its lowercase device id):
///
/// - each agent tab on a Mac that works or waits (`WorkspaceTab.agentStatus`) is an agent, its
///   session the tab's id;
/// - a tab's newest finished or failed turn in the Feed (within `ActivityPlan.freshness`) makes
///   an idle tab's agent done or failed;
/// - each Feed card that needs the person (a question, a permission, a terminal agent's ask) is
///   an ask, named by its push's event id so an answer finds the notification it came with;
/// - the main Chief at work on a Mac is an agent named "Chief" (`isChief`).
enum SurfaceSnapshotBuilder {
    static func make(_ input: SurfaceSnapshotInput) -> SurfaceSnapshot {
        guard input.signedIn else { return .empty(.signedOut, at: input.now) }
        var seen: Set<String> = []
        let macs = input.macs.compactMap { mac -> SurfaceMac? in
            let id = macKey(mac.id)
            guard seen.insert(id).inserted else { return nil }
            return SurfaceMac(id: id, name: mac.name, online: mac.isOnline)
        }
        var agents: [SurfaceAgent] = []
        var agentIDs: Set<String> = []
        for workspace in input.workspaces where !workspace.macID.isEmpty {
            let mac = macKey(workspace.macID)
            for tab in workspace.tabStubs where tab.isAgent {
                guard let status = tab.agentStatus else { continue }
                let id = SurfaceAgent.id(mac: mac, session: tab.id)
                let name = agentName(tab.harness)
                let phase: SurfacePhase = status == .working ? .working : .needsYou
                agents.append(SurfaceAgent(
                    macID: mac, sessionID: tab.id, name: name, workspace: nonEmpty(workspace.title), phase: phase,
                    detail: tab.agentTask.flatMap(plainLine), startedAt: phase == .working ? input.workingSince[id] : nil,
                    updatedAt: workspace.lastActivityAt))
                agentIDs.insert(id)
            }
        }
        // The newest turn end per tab, for tabs whose agent no longer works.
        var ended: [String: FeedItem] = [:]
        for item in input.feed {
            guard let mac = item.macID.map(macKey), !mac.isEmpty, !item.isDone,
                  input.now.timeIntervalSince(item.createdAt) < ActivityPlan.freshness else { continue }
            switch item.kind {
            case .response, .finished, .failed: break
            default: continue
            }
            let id = SurfaceAgent.id(mac: mac, session: item.tabID)
            if let known = ended[id], known.createdAt >= item.createdAt { continue }
            ended[id] = item
        }
        for (id, item) in ended.sorted(by: { $0.key < $1.key }) where !agentIDs.contains(id) {
            guard let mac = item.macID.map(macKey) else { continue }
            agents.append(SurfaceAgent(
                macID: mac, sessionID: item.tabID, name: item.agentName, workspace: nonEmpty(item.workspaceTitle),
                phase: item.kind == .failed ? .failed : .done, detail: plainLine(item.markdown), updatedAt: item.createdAt))
        }
        if let chief = input.chief, chief.working || chief.needsYou {
            let mac = macKey(chief.macID)
            agents.append(SurfaceAgent(
                macID: mac, sessionID: chiefSession, name: "Chief", phase: chief.needsYou ? .needsYou : .working,
                detail: chief.step.flatMap(plainLine), startedAt: chief.working ? (chief.since ?? input.workingSince[SurfaceAgent.id(mac: mac, session: chiefSession)]) : nil,
                updatedAt: chief.since ?? input.now, isChief: true))
        }
        let names = Dictionary(macs.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let asks = input.feed.compactMap { ask($0, macNames: names) }
        return SurfaceSnapshot(generatedAt: input.now, connection: input.offline ? .offline : .live, previews: input.previews,
                               macs: macs, agents: agents, asks: asks)
    }

    /// A Mac's key on every glanceable surface: its device id in lowercase, as the service keys its
    /// activities, their push tokens and push-to-start (PROTOCOL.md "Live Activities").
    static func macKey(_ id: String) -> String { id.lowercased() }

    /// The session id a Chief task has in a snapshot (`SurfaceRoute.agent` opens Chief for it).
    static let chiefSession = "chief"

    /// A Feed card that waits on the person, as an ask.
    static func ask(_ item: FeedItem, macNames: [String: String]) -> SurfaceAsk? {
        guard item.needsYou, let mac = item.macID.map(macKey), !mac.isEmpty else { return nil }
        let eventID = eventID(of: item)
        switch item.kind {
        case .question(let question):
            let first = question.items.first
            let single = question.items.count == 1 && first?.multiSelect == false
            return SurfaceAsk(eventID: eventID, macID: mac, macName: macNames[mac], sessionID: item.tabID, kind: .question,
                              agent: item.agentName, prompt: plainLine(question.summary) ?? "",
                              options: single ? (first?.options.map(\.label) ?? []) : [],
                              allowsText: first?.allowsOther ?? false, postedAt: item.createdAt)
        case .permission(let request):
            return SurfaceAsk(eventID: eventID, macID: mac, macName: macNames[mac], sessionID: item.tabID, kind: .permission,
                              agent: item.agentName, prompt: plainLine(item.markdown) ?? "",
                              allowsAlways: request.options.contains { $0.kind == .allowAlways }, postedAt: item.createdAt)
        case .needsInput:
            // Answered in its terminal: no buttons, a tap opens it (a question with no options).
            return SurfaceAsk(eventID: eventID, macID: mac, macName: macNames[mac], sessionID: item.tabID, kind: .question,
                              agent: item.agentName, prompt: plainLine(item.markdown) ?? "", postedAt: item.createdAt)
        default:
            return nil
        }
    }

    /// The push event id of a Feed card's ask: an agent chat's ask (`ask-<permission>`) is pushed as
    /// `p-<permission>` (cmux-mobile-host `notify.rs` `event_id`: the id's safe characters, at most 64).
    /// A terminal agent's card keeps its own id: its push names it otherwise, so an answer opens the app.
    static func eventID(of item: FeedItem) -> String {
        guard !item.opensTerminal, item.id.hasPrefix(askPrefix) else { return item.id }
        return pushEventID(prefix: "p", item.id.dropFirst(askPrefix.count))
    }

    static let askPrefix = "ask-"

    static func pushEventID(prefix: String, _ part: Substring) -> String {
        let safe = part.filter { $0.isASCII && ($0.isLetter || $0.isNumber || ".:_-".contains($0)) }
        return String((prefix + "-" + safe).prefix(64))
    }

    /// "Claude", "Codex", else the harness capitalized, else "Agent" (`WorkspaceTab.agentName`).
    static func agentName(_ harness: String?) -> String {
        WorkspaceTab(id: "", kind: .agent, title: "", harness: harness).agentName
    }

    /// One line of plain text: the first non-empty line, markdown emphasis and headings dropped.
    static func plainLine(_ text: String) -> String? {
        guard let line = text.split(whereSeparator: \.isNewline).lazy
            .map({ $0.trimmingCharacters(in: .whitespaces) }).first(where: { !$0.isEmpty }) else { return nil }
        var plain = line.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "__", with: "")
        while plain.hasPrefix("#") { plain.removeFirst() }
        plain = plain.trimmingCharacters(in: .whitespaces)
        if plain.count > maxLine { plain = String(plain.prefix(maxLine - 1)) + "…" }
        return plain.isEmpty ? nil : plain
    }

    static let maxLine = 160

    private static func nonEmpty(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : trimmed
    }
}
