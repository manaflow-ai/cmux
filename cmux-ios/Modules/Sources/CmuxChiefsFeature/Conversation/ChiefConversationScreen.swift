import CmuxConversationCore
import CmuxConversationUI
import CmuxDomain
import SwiftUI
import UIKit

/// A Chief's conversation: CmuxConversation's Messages-style transcript over the Chief's
/// ``ChiefConversation`` port, pushed on the Chiefs tab's navigation stack.
///
/// The conversation draws its own glass header (back, avatar, name, the page menu) and owns the
/// bottom edge (the composer), so the navigation bar and the tab bar are hidden while it is up;
/// the header's back button and the system left-edge swipe both pop it. The header's avatar and
/// name push Chief's info (``ChiefInfoScreen``) on the same stack, as Messages pushes contact
/// details.
public struct ChiefConversationScreen: View {
    let chief: Chief
    let conversations: any ChiefConversations
    @Environment(\.dismiss) private var dismiss
    @State private var holder = ChiefConversationHolder()
    @State private var showsInfo = false
    @State private var link = ChiefScreenLink()

    public init(chief: Chief, conversations: any ChiefConversations) {
        self.chief = chief
        self.conversations = conversations
    }

    public var body: some View {
        let model = holder.model(for: chief, in: conversations)
        ChiefConversationHost(model: model, link: link, back: { dismiss() }, openInfo: { showsInfo = true })
            .ignoresSafeArea()
            .toolbar(.hidden, for: .navigationBar)
            .toolbar(.hidden, for: .tabBar)
            .navigationBarBackButtonHidden()
            .navigationDestination(isPresented: $showsInfo) {
                // Message: back to the conversation with the keyboard up.
                ChiefInfoScreen(model: model) { [link] in
                    link.container?.focusesComposerOnAppear = true
                    showsInfo = false
                }
            }
    }
}

/// Keeps the screen's model for as long as the screen is on the stack: made on first draw, not
/// each time the parent builds the screen's value again.
@MainActor
final class ChiefConversationHolder {
    private var model: ChiefConversationModel?

    func model(for chief: Chief, in conversations: any ChiefConversations) -> ChiefConversationModel {
        if let model, model.conversation.chief.id == chief.id { return model }
        let made = ChiefConversationModel(conversations.conversation(for: chief))
        model = made
        return made
    }
}

/// The conversation screen's UIKit container, for the info page's Message button (it focuses the
/// composer once the pop settles).
@MainActor
final class ChiefScreenLink {
    weak var container: ChiefConversationContainer?
}

extension ConversationPresentationOptions {
    /// Chief's look: "Message Chief" in the field, Chief's service line at the transcript's
    /// start in place of Messages' "iMessage / Encrypted", and the page menu's glyph as the
    /// header's trailing button, under the system's own scroll edge.
    static var chief: ConversationPresentationOptions {
        ConversationPresentationOptions(
            placeholder: "Message Chief",
            serviceTitle: "Chief",
            serviceSubtitle: "Runs your agents",
            trailingSymbol: ChiefPageMenu.symbol,
            header: ConversationHeaderPresentation(
                scrollEdge: .system,
                actionAccessibilityLabel: ChiefPageMenu.title,
                avatarAccessibilityLabel: "Chief",
                avatarAccessibilityHint: "Opens Chief's settings"
            )
        )
    }
}

struct ChiefConversationHost: UIViewControllerRepresentable {
    let model: ChiefConversationModel
    let link: ChiefScreenLink
    let back: () -> Void
    let openInfo: () -> Void

    func makeUIViewController(context: Context) -> ChiefConversationContainer {
        let conversation = ConversationViewController(store: model.store, options: .chief)
        let container = ChiefConversationContainer(conversation: conversation, model: model)
        container.openInfo = openInfo
        link.container = container
        configure(conversation)
        return container
    }

    func updateUIViewController(_ container: ChiefConversationContainer, context: Context) {
        container.openInfo = openInfo
        link.container = container
        configure(container.conversation)
    }

    private func configure(_ conversation: ConversationViewController) {
        conversation.onBack = back
        // Reply with Selection: the reply to that message opens with the selected words quoted,
        // before whatever was already typed.
        conversation.onReplyWithSelection = { [weak conversation] reply in
            _ = conversation?.beginReply(toMessageID: reply.messageID, prefix: reply.markdownQuote)
        }
    }
}
