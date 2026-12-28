import CmuxAgentBrands
import CmuxMobileModel
import Foundation

/// A started chat's pick of another agent's model, held for its next message as the Mac's composer
/// holds one (`forkHold.ts`): the chips show it, nothing runs until Send, and Send forks the chat
/// onto it in the same tab (``AgentChatTabActions/switchAgent``).
struct HeldAgentPick: Equatable {
    /// The Mac's session the pick was made in; only that chat's next message takes it. nil: a mock.
    let chatID: String?
    let agent: AgentHarnessChoice
    /// The model picked; nil for an agent that lists none, which starts on its own.
    let model: String?
    /// Names this pick's fork to the Mac: a Send repeated after a lost answer gets the same fork.
    private(set) var request = UUID().uuidString.lowercased()
    private var sentAt: ChatPoint?
    /// The level the chip shows and the chat goes on with; nil when the model takes none.
    var effort: String?

    /// `effort`: the chat's level, carried when the picked model takes it, else the level a new chat
    /// on that model starts at.
    init(chatID: String?, agent: AgentHarnessChoice, model: String?, effort: String?) {
        self.chatID = chatID
        self.agent = agent
        self.model = model == "default" ? nil : model
        self.effort = AgentNewChatChoices(harness: agent)
            .effort(AgentChatStart(harness: agent.id, model: self.model, effort: effort))
    }

    /// How far the chat was at a Send.
    struct ChatPoint: Equatable {
        /// The newest turn read: reading earlier ones is not the chat going on.
        var turn: String?
        var running: Bool
    }

    /// A Send with the chat at `point`. Once the chat went on since the last one, the fork that one may
    /// have made lacks what came after, so this Send asks for another.
    mutating func sending(at point: ChatPoint) {
        if let sentAt, sentAt != point { request = UUID().uuidString.lowercased() }
        sentAt = point
    }

    var start: AgentChatStart { AgentChatStart(harness: agent.id, model: model, effort: effort) }
    var modelName: String? { agent.model(model)?.displayName ?? model }
    /// The agent as its row in the picker names it.
    var agentName: String { AgentPickerList.title(family: agent.family) ?? agent.name }
    /// The agent's mark ("claude"), else its harness id.
    var family: String { agent.family.isEmpty ? agent.id : agent.family }
}
