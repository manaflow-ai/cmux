public import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// Hairline Canvas layout for Send Feedback:
/// - Header (44 pt): "Send Feedback" left, founders@cmux.com copy button + × close button right
/// - 0.5 pt hairline
/// - Body: borderless message editor (144 pt), attachment rows, inline error line, near-limit char counter
/// - 0.5 pt hairline
/// - Reply to row (38 pt): "Reply to" label + borderless email input
/// - 0.5 pt hairline
/// - Bottom bar (48 pt): "Attach files" button left, Cancel + Send ⌘↵ right
extension SendFeedbackView {
    static var width: CGFloat { 468 * Typography.userScale }
    static var messageHeight: CGFloat { 144 * Typography.userScale }
    static var horizontalInset: CGFloat { 18 * Typography.userScale }
    var bodyContentWidth: CGFloat { Self.width - 2 * Self.horizontalInset }

    func build() {
        let scale = Typography.userScale
        let inset = Self.horizontalInset
        let width = Self.width
        let bodyWidth = bodyContentWidth

        titleLabel.font = Typography.system(.default, size: 13.5 * scale, weight: .semibold)
        titleLabel.isSelectable = false

        for label in [successBody, problemLabel] {
            label.font = Typography.body
            label.preferredMaxLayoutWidth = bodyWidth
            label.widthAnchor.constraint(equalToConstant: bodyWidth).isActive = true
            label.isSelectable = false
        }
        successBody.isSelectable = true
        successBody.focusRingType = .none
        successTitle.font = Typography.system(.default, size: 14.5 * scale, weight: .semibold)
        successTitle.isSelectable = false

        emailCaption.font = Typography.system(.default, size: 12 * scale, weight: .regular)
        emailCaption.setContentHuggingPriority(.required, for: .horizontal)
        emailCaption.setContentCompressionResistancePriority(.required, for: .horizontal)

        counterLabel.font = Typography.captionDigits
        counterLabel.alignment = .right
        counterLabel.widthAnchor.constraint(equalToConstant: bodyWidth).isActive = true

        emailField.font = Typography.system(.default, size: 12.5 * scale, weight: .regular)
        emailField.placeholderString = FeedbackStrings.emailPlaceholder
        emailField.isBordered = false
        emailField.drawsBackground = false
        emailField.fill = { .clear }
        emailField.delegate = self
        emailField.stringValue = draft.email
        emailField.setAccessibilityLabel(FeedbackStrings.email)
        emailField.identifier = NSUserInterfaceItemIdentifier("cmux.sendFeedback.email")
        emailField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        // Header band (44 pt)
        let header = NSStackView(views: [titleLabel, NSView(), foundersButton, closeButton])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 6 * scale
        header.edgeInsets = NSEdgeInsets(top: 0, left: inset, bottom: 0, right: 12 * scale)
        header.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            header.widthAnchor.constraint(equalToConstant: width),
            header.heightAnchor.constraint(equalToConstant: 44 * scale),
        ])

        // Body band (borderless editor + attachments + near-limit counter + inline error)
        buildMessage(width: bodyWidth)
        attachList()
        let body = NSStackView(views: [messageScroll, attachmentList, counterLabel, problemLabel])
        body.orientation = .vertical
        body.alignment = .leading
        body.spacing = 8 * scale
        body.edgeInsets = NSEdgeInsets(top: 14 * scale, left: inset, bottom: 12 * scale, right: inset)
        body.translatesAutoresizingMaskIntoConstraints = false
        body.widthAnchor.constraint(equalToConstant: width).isActive = true

        // Reply to band (38 pt) with an inset focus ring shown when Send is pressed with feedback text and no valid email
        replyRow.translatesAutoresizingMaskIntoConstraints = false
        replyRow.identifier = NSUserInterfaceItemIdentifier("cmux.sendFeedback.replyRow")

        replyFocusRing.translatesAutoresizingMaskIntoConstraints = false
        replyFocusRing.wantsLayer = true
        replyFocusRing.layer?.cornerRadius = Metrics.buttonCornerRadius
        replyFocusRing.layer?.cornerCurve = .continuous
        replyFocusRing.isHidden = true
        replyFocusRing.identifier = NSUserInterfaceItemIdentifier("cmux.sendFeedback.replyFocusRing")

        let replyContent = NSStackView(views: [emailCaption, emailField])
        replyContent.orientation = .horizontal
        replyContent.alignment = .centerY
        replyContent.spacing = 8 * scale
        replyContent.translatesAutoresizingMaskIntoConstraints = false

        replyRow.addSubview(replyFocusRing)
        replyRow.addSubview(replyContent)
        NSLayoutConstraint.activate([
            replyRow.widthAnchor.constraint(equalToConstant: width),
            replyRow.heightAnchor.constraint(equalToConstant: 38 * scale),
            replyFocusRing.leadingAnchor.constraint(equalTo: replyRow.leadingAnchor, constant: 10 * scale),
            replyFocusRing.trailingAnchor.constraint(equalTo: replyRow.trailingAnchor, constant: -10 * scale),
            replyFocusRing.topAnchor.constraint(equalTo: replyRow.topAnchor, constant: 4 * scale),
            replyFocusRing.bottomAnchor.constraint(equalTo: replyRow.bottomAnchor, constant: -4 * scale),
            replyContent.leadingAnchor.constraint(equalTo: replyRow.leadingAnchor, constant: inset),
            replyContent.trailingAnchor.constraint(equalTo: replyRow.trailingAnchor, constant: -inset),
            replyContent.centerYAnchor.constraint(equalTo: replyRow.centerYAnchor),
        ])

        // Footer band (48 pt): Attach files left, Cancel + Send ⌘↵ right
        attachButton.identifier = NSUserInterfaceItemIdentifier("cmux.sendFeedback.attach")
        cancelButton.identifier = NSUserInterfaceItemIdentifier("cmux.sendFeedback.cancel")
        sendButton.identifier = NSUserInterfaceItemIdentifier("cmux.sendFeedback.send")
        doneButton.identifier = NSUserInterfaceItemIdentifier("cmux.sendFeedback.done")

        let rightButtons = NSStackView(views: [cancelButton, sendButtonSlot])
        rightButtons.orientation = .horizontal
        rightButtons.alignment = .centerY
        rightButtons.spacing = 8 * scale

        let footer = NSStackView(views: [attachButton, NSView(), rightButtons])
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = 8 * scale
        footer.edgeInsets = NSEdgeInsets(top: 0, left: 14 * scale, bottom: 0, right: 12 * scale)
        footer.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            footer.widthAnchor.constraint(equalToConstant: width),
            footer.heightAnchor.constraint(equalToConstant: 48 * scale),
        ])

        for divider in [headerDivider, replyDivider, footerDivider] {
            divider.widthAnchor.constraint(equalToConstant: width).isActive = true
        }

        // Form stack (flush bands separated by hairlines)
        form.orientation = .vertical
        form.alignment = .leading
        form.spacing = 0
        form.translatesAutoresizingMaskIntoConstraints = false
        for sub in [body, replyDivider, replyRow, footerDivider, footer] {
            form.addArrangedSubview(sub)
        }

        // Success view
        let doneRow = NSStackView(views: [NSView(), doneButton])
        doneRow.orientation = .horizontal
        doneRow.widthAnchor.constraint(equalToConstant: bodyWidth).isActive = true
        success.orientation = .vertical
        success.alignment = .leading
        success.spacing = 10 * scale
        success.edgeInsets = NSEdgeInsets(top: 18 * scale, left: inset, bottom: 16 * scale, right: inset)
        success.translatesAutoresizingMaskIntoConstraints = false
        for sub in [successTitle, successBody, doneRow] {
            success.addArrangedSubview(sub)
        }

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        for sub in [header, headerDivider, form, success] {
            stack.addArrangedSubview(sub)
        }

        // The content sits in a sibling above the material, not inside the glass's own view (nxdog75).
        surface.translatesAutoresizingMaskIntoConstraints = false
        addSubview(surface)
        addSubview(stack)
        NSLayoutConstraint.activate([
            surface.leadingAnchor.constraint(equalTo: leadingAnchor), surface.trailingAnchor.constraint(equalTo: trailingAnchor),
            surface.topAnchor.constraint(equalTo: topAnchor), surface.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            widthAnchor.constraint(equalToConstant: width),
        ])
    }

    private func buildMessage(width: CGFloat) {
        let scale = Typography.userScale
        messageView.isRichText = false
        messageView.importsGraphics = false
        messageView.allowsUndo = true // undo-safe: code writes the message only through replaceAllTextUndoably (setMessage)
        messageView.font = Typography.system(.default, size: 14 * scale, weight: .regular)
        messageView.drawsBackground = false
        messageView.textContainerInset = .zero
        messageView.textContainer?.lineFragmentPadding = 0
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
        messageView.onPasteFiles = { [weak self] urls in self?.addImages(urls) }
        messageView.onPasteImageData = { [weak self] data in self?.addPastedImage(data) }
        messageView.onTab = { [weak self] backward in
            guard let self else { return }
            _ = FocusRoute(.person, "Tab out of the feedback message").moveKeyboard(in: self.window, to: backward ? self.attachButton : self.emailField)
        }
        messageScroll.documentView = messageView
        messageScroll.hasVerticalScroller = true
        SystemScrollers.follow(messageScroll)
        messageScroll.drawsBackground = false
        messageScroll.borderType = .noBorder
        messageScroll.translatesAutoresizingMaskIntoConstraints = false
        messageScroll.widthAnchor.constraint(equalToConstant: width).isActive = true
        messageScroll.heightAnchor.constraint(equalToConstant: Self.messageHeight).isActive = true
    }

    private func attachList() {
        attachmentList.orientation = .vertical
        attachmentList.alignment = .leading
        attachmentList.spacing = 6 * Typography.userScale
        attachmentList.identifier = NSUserInterfaceItemIdentifier("cmux.sendFeedback.attachments")
    }

    /// Puts every control in step with the draft and the send: the count, Send, the file rows, the red line,
    /// form or thanks; then fits the modal to its content (the overlay host follows the frame).
    func refresh() {
        let count = draft.message.count
        counterLabel.stringValue = "\(count)/\(settings.maxMessageLength)"
        counterLabel.isHidden = count <= Int(Double(settings.maxMessageLength) * 0.8)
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
        let scale = Typography.userScale
        let iconName: IconName = attachment.isVideo ? .mediaPlay : .sitePermissionImages
        let icon = NSImageView(image: NSImage.icon(iconName, size: 13))
        icon.setContentHuggingPriority(.required, for: .horizontal)
        let name = ChromeLabel(labelWithString: attachment.fileName)
        name.font = Typography.system(.default, size: 12 * scale, weight: .regular)
        name.lineBreakMode = .byTruncatingMiddle
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let size = ChromeLabel(labelWithString: attachment.displaySize)
        size.font = Typography.captionDigits
        size.setContentHuggingPriority(.required, for: .horizontal)
        let remove = FeedbackRemoveButton(id: attachment.id, target: self, action: #selector(removePressed(_:)))
        let row = NSStackView(views: [icon, name, NSView(), size, remove])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 7 * scale
        row.edgeInsets = NSEdgeInsets(top: 0, left: 9 * scale, bottom: 0, right: 6 * scale)
        row.wantsLayer = true
        row.layer?.cornerRadius = Metrics.buttonCornerRadius
        row.layer?.cornerCurve = .continuous
        row.identifier = NSUserInterfaceItemIdentifier("cmux.sendFeedback.attachment.\(attachment.id.uuidString)")
        NSLayoutConstraint.activate([
            row.widthAnchor.constraint(equalToConstant: bodyContentWidth),
            row.heightAnchor.constraint(equalToConstant: 30 * scale),
        ])
        return row
    }

    @objc private func removePressed(_ sender: FeedbackRemoveButton) { removeAttachment(id: sender.attachmentID) }

    func applyColors() {
        performWithTheme {
            let primary = Palette.textPrimary
            let secondary = Palette.textSecondary
            let tertiary = Palette.textTertiary
            let danger = Palette.danger
            let focusRing = Palette.focusRing
            let caret = Palette.caret
            let overLimit = draft.message.count > settings.maxMessageLength
            let increaseContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
            let radius = Metrics.buttonCornerRadius
            let state = PaintState(
                isEmailHighlighted: isEmailHighlighted,
                overLimit: overLimit,
                increaseContrast: increaseContrast,
                cornerRadius: radius,
                primary: primary.cgColor,
                secondary: secondary.cgColor,
                tertiary: tertiary.cgColor,
                danger: danger.cgColor,
                focusRing: focusRing.cgColor,
                caret: caret.cgColor
            )
            if appliedPaintState != state {
                titleLabel.textColor = primary
                successTitle.textColor = primary
                successBody.textColor = secondary
                emailCaption.textColor = tertiary
                if replyFocusRing.isHidden != !isEmailHighlighted { replyFocusRing.isHidden = !isEmailHighlighted }
                if let ringLayer = replyFocusRing.layer {
                    if ringLayer.borderColor != state.focusRing { ringLayer.borderColor = state.focusRing }
                    let borderWidth: CGFloat = increaseContrast ? 2 : 1.5
                    if ringLayer.borderWidth != borderWidth { ringLayer.borderWidth = borderWidth }
                    if ringLayer.cornerRadius != radius { ringLayer.cornerRadius = radius }
                    if ringLayer.cornerCurve != .continuous { ringLayer.cornerCurve = .continuous }
                }
                counterLabel.textColor = overLimit ? danger : secondary
                problemLabel.textColor = danger
                messageView.textColor = primary
                messageView.insertionPointColor = caret
                messageView.placeholderColor = tertiary
                appliedPaintState = state
            }
            emailField.applyThemeColors()
            foundersButton.applyColors()
            closeButton.applyColors()
            attachButton.applyColors()
            headerDivider.applyColors()
            replyDivider.applyColors()
            footerDivider.applyColors()
            let rows = attachmentList.arrangedSubviews
            guard !rows.isEmpty else { return }
            let rowFill = Palette.hoverFill.cgColor
            let rowBorderWidth = 1 / max(window?.backingScaleFactor ?? 2, 1)
            let rowBorderColor = Palette.separator.cgColor
            for row in rows {
                if let rowLayer = row.layer {
                    if rowLayer.backgroundColor != rowFill { rowLayer.backgroundColor = rowFill }
                    if rowLayer.borderWidth != rowBorderWidth { rowLayer.borderWidth = rowBorderWidth }
                    if rowLayer.borderColor != rowBorderColor { rowLayer.borderColor = rowBorderColor }
                }
                var firstLabel: ChromeLabel?
                var lastLabel: ChromeLabel?
                for subview in row.subviews {
                    if let label = subview as? ChromeLabel {
                        if firstLabel == nil { firstLabel = label } else { lastLabel = label }
                    } else if let button = subview as? NSButton {
                        if button.contentTintColor != secondary { button.contentTintColor = secondary }
                    } else if let image = subview as? NSImageView {
                        if image.contentTintColor != secondary { image.contentTintColor = secondary }
                    }
                }
                if let firstLabel, firstLabel.textColor != primary { firstLabel.textColor = primary }
                if let lastLabel, lastLabel.textColor != tertiary { lastLabel.textColor = tertiary }
            }
        }
    }
}

extension SendFeedbackView: NSTextFieldDelegate {
    public func controlTextDidChange(_ notification: Notification) { emailChanged() }

    /// Return in the email field sends (Classic's default button); Tab moves to Attach files, Shift-Tab back to Message.
    public func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            submit()
            return true
        case #selector(NSResponder.insertTab(_:)):
            _ = FocusRoute(.person, "Tab from the feedback email to Attach files").moveKeyboard(in: window, to: attachButton)
            return true
        case #selector(NSResponder.insertBacktab(_:)):
            _ = FocusRoute(.person, "Shift-Tab from the feedback email to the message").moveKeyboard(in: window, to: messageView)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            closePressed()
            return true
        default:
            return false
        }
    }
}
