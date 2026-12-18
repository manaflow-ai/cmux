#if canImport(UIKit)
import CmuxConversationCore
import UIKit

/// Something up the responder chain that runs the app's button under a message
/// (``ConversationStore/messageAction``).
@MainActor
protocol ConversationMessageActionHandling: AnyObject {
    func performMessageAction(messageID: String)
}

extension ConversationViewController: ConversationMessageActionHandling {
    func performMessageAction(messageID: String) {
        store.performMessageAction(messageID: messageID)
    }
}

extension MessageCell {
    /// Created on first use: few rows ever carry the app's button.
    var actionButton: UIButton {
        if let actionButtonIfLoaded { return actionButtonIfLoaded }
        let made = UIButton(type: .system)
        made.isHidden = true
        made.accessibilityIdentifier = "conversation.message.action"
        made.addAction(UIAction { [weak self] _ in self?.requestAction() }, for: .touchUpInside)
        shiftable.addSubview(made)
        actionButtonIfLoaded = made
        return made
    }

    /// Shows the app's button under the message where the layout put it (``MessageCellLayout/actionFrame``).
    func configureAction(model: MessageRowModel, layout: MessageCellLayout) {
        guard let title = model.action, let frame = layout.actionFrame else {
            actionButtonIfLoaded?.isHidden = true
            return
        }
        let button = actionButton
        var config = UIButton.Configuration.plain()
        config.image = UIImage(systemName: "arrow.clockwise", withConfiguration: UIImage.SymbolConfiguration(pointSize: 10, weight: .bold))
        config.imagePadding = 3
        config.contentInsets = .zero
        config.baseForegroundColor = .tintColor
        var attributes = AttributeContainer()
        attributes.font = ConversationTheme.footerFont
        config.attributedTitle = AttributedString(title, attributes: attributes)
        button.configuration = config
        button.accessibilityLabel = title
        button.isHidden = false
        let size = button.intrinsicContentSize
        let x = model.isOutgoing ? frame.maxX - size.width : frame.minX
        // At least 28 pt to tap, as Replay; taller at the accessibility sizes.
        let height = max(28, size.height)
        button.frame = CGRect(x: x, y: frame.midY - height / 2, width: size.width, height: height)
    }

    private func requestAction() {
        guard let messageID = model?.message.id else { return }
        var responder: UIResponder? = next
        while let current = responder {
            if let handler = current as? any ConversationMessageActionHandling {
                handler.performMessageAction(messageID: messageID)
                return
            }
            responder = current.next
        }
    }
}

#endif
