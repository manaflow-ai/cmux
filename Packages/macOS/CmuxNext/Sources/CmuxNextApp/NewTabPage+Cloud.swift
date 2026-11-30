import CmuxNextAgentPane
import CmuxNextCloud
import CmuxNextMacScreen
import CmuxNextTabs

extension NewTabPage {
    /// A New Tab page opened from Cloud chat `chat` (``CloudChatFocus/pick(terminal:browser:text:run:keep:picked:)``): true once
    /// the pick opened on the chat's machine, in its folder there, and the page closed; false to pick as before. A Mac
    /// Screen pairing link is never typed anywhere: the page's own refusal says so.
    static func opensOnCloud(_ request: AgentPaneOpenTab, chat: AgentTabKey, services: AppServices, close: @MainActor () -> Void) -> Bool {
        guard MacScreenPages.pairingLinkRefusal(for: request.text) == nil,
              let pick = CloudChatFocus.pick(terminal: request.kind == .terminal, browser: request.kind == .browser, text: request.text, run: request.run, keep: request.keep,
                                                 picked: request.picked)
        else { return false }
        let opened = switch pick {
        case .terminal(let typing): CloudFrontedChats.openOnCloud(.terminal, chat: chat, typing: typing, services: services)
        case .browser: CloudFrontedChats.openOnCloud(.browser, chat: chat, services: services)
        }
        if opened { close() }
        return opened
    }
}
