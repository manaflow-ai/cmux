import AppKit
import CmuxHomeCore
import CmuxNextActions
import CmuxNextHomeEngine
import CmuxNextHostedChief

extension AppServices: ChiefComputerHost {
    func chiefDisplayName(_ conversation: String) -> String { home.chiefName(of: ConversationID(conversation)) ?? HomeStrings.chiefName }
    var defaultChiefConversation: String? { home.defaultChiefConversation }
    var computerControl: ChiefComputerControlStore { localComputerControl }
    var chiefBrainRoute: HomeChiefHostedEngine.Send { home.hostedChief.brainRoute }
    func chiefComputerPointerPainter(chief: @escaping () -> String) -> (CALayer) -> (CGPoint?) -> Void { { _ in { _ in } } }
    func chiefComputerControlSource(agent: String?, machine: String?) -> HomeChiefComputerControlSource? { nil }
    func showChiefSettings() { try? settingsWindow.show(section: nil, focus: true, route: "#/settings/chief") }
}
