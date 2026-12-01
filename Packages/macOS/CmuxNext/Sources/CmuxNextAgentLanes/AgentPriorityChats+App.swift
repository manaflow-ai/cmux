public import CmuxNextActions
import CmuxNextAgentPane
public import CmuxNextPalette

extension AgentPriorityChats {
    /// The app's Priority chats: this Mac's lanes and the Chief home's. No daemon archives a chat
    /// (the acpmux daemon is gone), so the archive request does nothing and Undo only shows the row again.
    @MainActor public static let app = makeApp()

    // A function, not the property's initial value: the archive closure is nonisolated, the stores main-actor.
    private static func makeApp() -> AgentPriorityChats {
        AgentPriorityChats(marks: .shared, stores: [.shared, .chief], archive: { _, _ in })
    }
}

/// The palette's list of Priority chats for a row action's `chat` argument, in rank order. Other
/// kinds fall through to `next`.
public final class PriorityChatTargetSource: PaletteTargetSource {
    private let chats: AgentPriorityChats
    private let next: any PaletteTargetSource

    public init(chats: AgentPriorityChats, next: any PaletteTargetSource) {
        self.chats = chats
        self.next = next
    }

    public func targets(of kind: ActionTargetKind) -> [PaletteTargetOption] {
        guard kind == .agentChat else { return next.targets(of: kind) }
        return chats.entries().map { entry in
            let place = [entry.project, entry.machine].compactMap(\.self).joined(separator: " · ")
            return PaletteTargetOption(id: entry.id, title: entry.title, subtitle: place.isEmpty ? nil : place, symbol: "bubble.left")
        }
    }

    public func title(of target: ActionTargetRef) -> String? {
        guard target.kind == .agentChat else { return next.title(of: target) }
        return chats.entry(target.id)?.title
    }

    public func currentDescription(of target: ActionTargetRef) -> String? {
        next.currentDescription(of: target)
    }
}
