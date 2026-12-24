package import CmuxNextActions
import CmuxNextDaemonService
import CmuxNextBrowser
import CmuxNextMacScreen
import Foundation

package extension NewTabSubmit {
    static func location<ID: Equatable>(_ workspace: String, panes order: [ID], selected: ID, label: String) -> String {
        guard order.count > 1, let index = order.firstIndex(of: selected) else { return workspace }
        return "\(workspace) › \(label) \(index + 1)"
    }

    /// True means the input was consumed, even if the destination was unavailable.
    /// Never fall back to a web search, a chat or another installed build.
    @MainActor
    @discardableResult
    static func openTyped(_ text: String, registry: ActionRegistry, linkScheme: String, background: Bool = false) -> Bool {
        guard BrowserURLResolver.containsCmuxLink(text) else { return false }
        if let refusal = MacScreenPages.pairingLinkRefusal(for: text) {
            registry.refuse(refusal)
            return true
        }
        guard let url = BrowserURLResolver.cmuxLinkURL(text),
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(),
              scheme == "https" || scheme == DeepLink.chiefScheme || scheme == linkScheme else {
            registry.refuse(RefusalStrings.linkNotRecognized(text))
            return true
        }
        if scheme != "https" { parts.scheme = linkScheme }
        guard let address = parts.string else {
            registry.refuse(RefusalStrings.linkNotRecognized(text))
            return true
        }
        _ = registry.perform("link.open", invocation: ActionInvocation(
            arguments: ["url": .string(address), "background": .bool(background)], origin: .user
        ))
        return true
    }
}
