import CmuxHomeCore
import CmuxNextActions
import CmuxNextHomeEngine
import CmuxNextHostedChief

extension AppServices: ChiefComputerHost {
    func chiefDisplayName(_ conversation: String) -> String { home.chiefName(of: ConversationID(conversation)) ?? HomeStrings.chiefName }
    var defaultChiefConversation: String? { home.defaultChiefConversation }
    var computerControl: ChiefComputerControlStore { localComputerControl }
    var chiefBrainRoute: HomeChiefHostedEngine.Send { home.hostedChief.brainRoute }
    func showChiefSettings() { try? settingsWindow.show(section: nil, focus: true, route: "#/settings/chief") }
}
