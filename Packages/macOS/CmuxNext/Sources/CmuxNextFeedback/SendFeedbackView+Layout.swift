public import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// The composer's views: the form (note, email, message, images, red line, Cancel and Send) or, once sent,
/// the thanks with Done. ``refresh()`` puts every control in step with the draft.
extension SendFeedbackView {
    static var width: CGFloat { 460 * Typography.userScale }
    static var messageHeight: CGFloat { 180 * Typography.userScale }
    var contentWidth: CGFloat { Self.width - 2 * Metrics.space5 }

    func build() {
        let padding = Metrics.space5, width = contentWidth
        titleLabel.font = Typography.title
        for label in [noteLabel, successBody, problemLabel] {
            label.font = Typography.body
            label.preferredMaxLayoutWidth = width
            label.widthAnchor.constraint(equalToConstant: width).isActive = true
        }
        successTitle.font = Typography.bodyEmphasized
        for label in [emailCaption, messageCaption] { label.font = Typography.bodyEmphasized }
        counterLabel.font = Typography.captionDigits
        attachHint.font = Typography.caption
        for label in [titleLabel, noteLabel, successTitle, successBody, problemLabel] { label.isSelectable = false }
        successBody.isSelectable = true

        emailField.font = Typography.body
        emailField.placeholderString = FeedbackStrings.emailPlaceholder
        emailField.delegate = self
        emailField.stringValue = draft.email
        emailField.setAccessibilityLabel(FeedbackStrings.email)
        emailField.identifier = NSUserInterfaceItemIdentifier("cmux.sendFeedback.email")
        let emailBox = ThemedFieldBox(field: emailField, height: Metrics.controlHeight)
        emailBox.widthAnchor.constraint(equalToConstant: width).isActive = true

        let messageHeader = NSStackView(views: [messageCaption, NSView(), counterLabel])
        messageHeader.orientation = .horizontal
        messageHeader.alignment = .centerY
        messageHeader.widthAnchor.constraint(equalToConstant: width).isActive = true
        buildMessage(width: width)

        attachButton.image = NSImage.icon(.composerAttach, size: 12)
        attachButton.imagePosition = .imageLeading
        attachButton.identifier = NSUserInterfaceItemIdentifier("cmux.sendFeedback.attach")
        let attachRow = NSStackView(views: [attachButton, attachHint])
        attachRow.orientation = .horizontal
        attachRow.spacing = Metrics.space2
        attachList()

        cancelButton.identifier = NSUserInterfaceItemIdentifier("cmux.sendFeedback.cancel")
        sendButton.identifier = NSUserInterfaceItemIdentifier("cmux.sendFeedback.send")
        doneButton.identifier = NSUserInterfaceItemIdentifier("cmux.sendFeedback.done")
        let buttons = NSStackView(views: [NSView(), cancelButton, sendButton])
        buttons.orientation = .horizontal
        buttons.spacing = Metrics.space2
        buttons.widthAnchor.constraint(equalToConstant: width).isActive = true
        let doneRow = NSStackView(views: [NSView(), doneButton])
        doneRow.orientation = .horizontal
        doneRow.widthAnchor.constraint(equalToConstant: width).isActive = true

        column(form, [noteLabel, emailCaption, emailBox, messageHeader, messageScroll, attachRow, attachmentList,
                      problemLabel, buttons])
        form.setCustomSpacing(Metrics.space1, after: emailCaption)
        form.setCustomSpacing(Metrics.space1, after: messageHeader)
        column(success, [successTitle, successBody, doneRow])
        column(stack, [titleLabel, form, success])
        stack.edgeInsets = NSEdgeInsets(top: padding, left: padding, bottom: padding, right: padding)
        stack.spacing = Metrics.space4
        // The content sits in a sibling above the material, not inside the glass's own view (nxdog75).
        surface.translatesAutoresizingMaskIntoConstraints = false
        addSubview(surface)
        addSubview(stack)
        NSLayoutConstraint.activate([
            surface.leadingAnchor.constraint(equalTo: leadingAnchor), surface.trailingAnchor.constraint(equalTo: trailingAnchor),
            surface.topAnchor.constraint(equalTo: topAnchor), surface.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            widthAnchor.constraint(equalToConstant: Self.width),
        ])
    }

    private func column(_ view: NSStackView, _ views: [NSView]) {
        view.orientation = .vertical
        view.alignment = .leading
        view.spacing = Metrics.space3
        view.translatesAutoresizingMaskIntoConstraints = false
        views.forEach(view.addArrangedSubview)
    }

    private func buildMessage(width: CGFloat) {
        messageView.isRichText = false
        messageView.importsGraphics = false
        messageView.allowsUndo = true // undo-safe: code writes the message only through replaceAllTextUndoably (setMessage)
        messageView.font = Typography.body
        messageView.drawsBackground = false
        messageView.textContainerInset = NSSize(width: Metrics.space2, height: Metrics.space2)
        messageView.isVerticallyResizable = true
        messageView.isHorizontallyResizable = false
        messageView.minSize = NSSize(width: 0, height: Self.messageHeight)
        messageView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        messageView.frame = NSRect(x: 0, y: 0, width: width, height: Self.messageHeight)
        messageView.autoresizingMask = [.width]
        messageView.textContainer?.widthTracksTextView = true
        messageView.placeholder = FeedbackStrings.messagePlaceholder
        messageView.setAccessibilityLabel(FeedbackStrings.message)
        messageView.identifier = NSUserInterfaceItemIdentifier("cmux.sendFeedback.message")
        messageView.onEdit = { [weak self] in self?.messageChanged() }
        messageView.onCancel = { [weak self] in self?.closePressed() }
        messageView.onSubmit = { [weak self] in self?.submit() }
        messageView.onTab = { [weak self] backward in
            guard let self else { return }
            _ = FocusRoute(.person, "Tab out of the feedback message").moveKeyboard(in: self.window, to: backward ? self.emailField : self.attachButton)
        }
        messageScroll.documentView = messageView
        messageScroll.hasVerticalScroller = true
        SystemScrollers.follow(messageScroll)
        messageScroll.drawsBackground = false
        messageScroll.borderType = .noBorder
        messageScroll.wantsLayer = true
        messageScroll.layer?.cornerRadius = Metrics.controlCornerRadius // radius-allow: a text box, a field, not a button
        messageScroll.layer?.cornerCurve = .continuous
        messageScroll.translatesAutoresizingMaskIntoConstraints = false
        messageScroll.widthAnchor.constraint(equalToConstant: width).isActive = true
        messageScroll.heightAnchor.constraint(equalToConstant: Self.messageHeight).isActive = true
    }

    private func attachList() {
        attachmentList.orientation = .vertical
        attachmentList.alignment = .leading
        attachmentList.spacing = Metrics.space1
        attachmentList.identifier = NSUserInterfaceItemIdentifier("cmux.sendFeedback.attachments")
    }

    /// Puts every control in step with the draft and the send: the count, Send, the image rows, the red line,
    /// form or thanks; then fits the modal to its content (the overlay host follows the frame).
    func refresh() {
        let count = draft.message.count
        counterLabel.stringValue = "\(count)/\(settings.maxMessageLength)"
        sendButton.isEnabled = canSubmit
        sendButton.retitle(isSubmitting ? FeedbackStrings.sending : FeedbackStrings.send)
        attachButton.isEnabled = !isSubmitting
        cancelButton.isEnabled = true
        problemLabel.stringValue = problemText ?? ""
        problemLabel.isHidden = (problemText ?? "").isEmpty
        form.isHidden = didSend
        success.isHidden = !didSend
        rebuildAttachmentRows()
        applyColors()
        setFrameSize(fittingSize)
    }

    private func rebuildAttachmentRows() {
        let shown = attachmentList.arrangedSubviews.compactMap { $0.identifier?.rawValue }
        let wanted = draft.attachments.map { "cmux.sendFeedback.attachment.\($0.id.uuidString)" }
        attachmentList.isHidden = wanted.isEmpty
        guard shown != wanted else { return }
        // visible-only: at most FeedbackSettings.maxAttachmentCount (10) rows, all on screen at once
        attachmentList.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for attachment in draft.attachments { attachmentList.addArrangedSubview(row(for: attachment)) }
    }

    private func row(for attachment: FeedbackAttachment) -> NSView {
        let icon = NSImageView(image: NSImage.icon(.sitePermissionImages, size: 12))
        let name = ChromeLabel(labelWithString: attachment.fileName)
        name.font = Typography.body
        name.lineBreakMode = .byTruncatingMiddle
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let size = ChromeLabel(labelWithString: attachment.displaySize)
        size.font = Typography.caption
        let remove = FeedbackRemoveButton(id: attachment.id, target: self, action: #selector(removePressed(_:)))
        let row = NSStackView(views: [icon, name, NSView(), size, remove])
        row.orientation = .horizontal
        row.spacing = Metrics.space2
        row.identifier = NSUserInterfaceItemIdentifier("cmux.sendFeedback.attachment.\(attachment.id.uuidString)")
        row.widthAnchor.constraint(equalToConstant: contentWidth).isActive = true
        return row
    }

    @objc private func removePressed(_ sender: FeedbackRemoveButton) { removeAttachment(id: sender.attachmentID) }

    func applyColors() {
        performWithTheme {
            titleLabel.textColor = Palette.textPrimary
            successTitle.textColor = Palette.textPrimary
            for label in [emailCaption, messageCaption] { label.textColor = Palette.textPrimary }
            for label in [noteLabel, successBody, attachHint] { label.textColor = Palette.textSecondary }
            counterLabel.textColor = draft.message.count > settings.maxMessageLength ? Palette.danger : Palette.textSecondary
            problemLabel.textColor = Palette.danger
            messageView.textColor = Palette.textPrimary
            messageView.insertionPointColor = Palette.caret
            messageView.placeholderColor = Palette.textTertiary
            messageScroll.layer?.backgroundColor = Palette.hoverFill.cgColor
            for row in attachmentList.arrangedSubviews {
                for case let label as ChromeLabel in row.subviews { label.textColor = Palette.textSecondary }
                for case let button as NSButton in row.subviews { button.contentTintColor = Palette.textSecondary }
                for case let image as NSImageView in row.subviews { image.contentTintColor = Palette.textSecondary }
            }
        }
    }
}

extension SendFeedbackView: NSTextFieldDelegate {
    public func controlTextDidChange(_ notification: Notification) { emailChanged() }

    /// Return in the email field sends (Classic's default button); Tab goes on to the message.
    public func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            submit()
            return true
        case #selector(NSResponder.insertTab(_:)):
            _ = FocusRoute(.person, "Tab from the feedback email to the message").moveKeyboard(in: window, to: messageView)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            closePressed()
            return true
        default:
            return false
        }
    }
}

/// An image row's x: removes that image.
final class FeedbackRemoveButton: NSButton {
    let attachmentID: UUID

    init(id: UUID, target: AnyObject, action: Selector) {
        attachmentID = id
        super.init(frame: .zero)
        image = NSImage.icon(.actionClose, size: 10)
        imagePosition = .imageOnly
        isBordered = false
        bezelStyle = .regularSquare
        focusRingType = .none
        self.target = target
        self.action = action
        setAccessibilityLabel(FeedbackStrings.removeAttachment)
        toolTip = FeedbackStrings.removeAttachment
        identifier = NSUserInterfaceItemIdentifier("cmux.sendFeedback.remove")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}
