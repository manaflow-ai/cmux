#if canImport(UIKit)
import CmuxConversationCore
import CmuxConversationGeometry
import UIKit

extension ConversationViewController: UIGestureRecognizerDelegate {
    func installGestures() {
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleHorizontalPan(_:)))
        pan.delegate = self
        pan.name = "conversation.horizontalPan"
        collectionView.addGestureRecognizer(pan)

        // Messages' context-menu timing (UIKit's click driver): the bubble
        // starts growing at 0.15 s; the menu opens on a lift after 0.4 s or
        // by itself at 0.725 s.
        let press = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        press.minimumPressDuration = MessagePressTiming.liftBegins
        press.name = Self.pressName
        press.delegate = self
        collectionView.addGestureRecognizer(press)
        let pressTimeout = UILongPressGestureRecognizer(target: self, action: #selector(handlePressTimeout(_:)))
        pressTimeout.minimumPressDuration = MessagePressTiming.clickTimeout
        pressTimeout.name = Self.pressTimeoutName
        pressTimeout.delegate = self
        collectionView.addGestureRecognizer(pressTimeout)

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.delegate = self
        tap.cancelsTouchesInView = false
        // Double-tap on a bubble: the tapback bar alone (Messages, iOS 26). Only where
        // tapbacks are offered (`ConversationFeatures.iOSTapbacks`); without it a tap on
        // a bubble does not wait out a second one.
        if ConversationFeatures.iOSTapbacks {
            let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
            doubleTap.numberOfTapsRequired = 2
            doubleTap.delegate = self
            doubleTap.name = "conversation.doubleTap"
            collectionView.addGestureRecognizer(doubleTap)
            // A tap on a bubble waits out a possible second tap; taps elsewhere
            // never reach the double-tap recognizer, so they are not delayed.
            tap.require(toFail: doubleTap)
        }
        collectionView.addGestureRecognizer(tap)
    }

    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        // The press clock starts with each new touch on the transcript.
        if gestureRecognizer.name == Self.pressName {
            touchDownUptime = touch.timestamp
            pressClaimedTouch = false
            pressOpenedMenu = false
            pressLiftUptime = nil
        }
        guard gestureRecognizer.name == "conversation.doubleTap" else { return true }
        // Not while bubble text is selected: that tap only ends the selection, at once.
        return !isSelecting && textSelection == nil
            && messageCell(at: touch.location(in: collectionView), requireContentHit: true)?.model?.message.seq != nil
    }

    public func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if let pan = gestureRecognizer as? UIPanGestureRecognizer, pan.name == "conversation.horizontalPan" {
            guard !isSelecting, !touchBelongsToTextSelection(pan.location(in: collectionView)) else { return false }
            let velocity = pan.velocity(in: collectionView)
            // Only a rightward drag on a bubble within 18 degrees of
            // horizontal is a reply (ChatKit's CKSwipeToReplyRules); a left
            // drag belongs to the transcript's scroll pan (send times).
            return velocity.x > 0 && replySwipeCell(at: pan.location(in: collectionView), velocity: velocity) != nil
        }
        if gestureRecognizer.name == Self.composerSwipeDownName {
            return composerSwipeDownShouldBegin()
        }
        if gestureRecognizer is UILongPressGestureRecognizer {
            return !isSelecting && !touchBelongsToTextSelection(gestureRecognizer.location(in: collectionView))
                && messageCell(at: gestureRecognizer.location(in: collectionView), requireContentHit: true) != nil
        }
        return true
    }

    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        let a = pressArbitration(gestureRecognizer), b = pressArbitration(other)
        if a == .press || b == .press {
            // Taps stay alive beside the press and decide at the lift
            // (tapMayOpenItem); see MessagePressTiming.recognizeTogether.
            return MessagePressTiming.recognizeTogether(a, b, isGrowing: pressedActions?.isPressing == true)
        }
        return gestureRecognizer is UITapGestureRecognizer || gestureRecognizer.name == Self.composerSwipeDownName
    }

    /// How the press arbitrates a recognizer on the transcript's touches.
    private func pressArbitration(_ recognizer: UIGestureRecognizer) -> MessagePressTiming.Gesture {
        if recognizer.name == Self.pressName || recognizer.name == Self.pressTimeoutName { return .press }
        if recognizer is UITapGestureRecognizer { return .tap }
        if recognizer is UIPanGestureRecognizer { return .pan }
        return .other
    }

    /// The transcript's tap actions (open a photo, file, link, card, thread,
    /// mention, the tapback bar...) run only when the lift did not open the
    /// menu: a press held to the click takes the touch, as in Messages.
    func tapMayOpenItem(_ tap: UITapGestureRecognizer) -> Bool {
        guard pressClaimedTouch, let began = touchDownUptime else { return true }
        // Judge the hold at the lift: the single tap runs only after the
        // double tap gives up, well after the finger left.
        let lift = pressLiftUptime ?? ProcessInfo.processInfo.systemUptime
        return !pressOpenedMenu && MessagePressTiming.tapOpensItem(afterHolding: lift - began)
    }

    static let pressName = "conversation.press"
    static let pressTimeoutName = "conversation.pressTimeout"

    /// The visible row whose tapback badge is under `point`. A badge hangs
    /// over the row above its own, where `messageCell(at:)` would find that
    /// other row (iOS 27 sim: taps on a badge's upper half did nothing).
    func reactionBadgeCell(at point: CGPoint) -> MessageCell? {
        let cells = collectionView.visibleCells.compactMap { $0 as? MessageCell }
            .sorted { $0.frame.minY < $1.frame.minY }
        let badges: [CGRect?] = cells.map { cell in
            cell.reactionBadgeIfLoaded.flatMap { $0.isHidden ? nil : $0.convert($0.bounds, to: collectionView) }
        }
        return ConversationTapbackGeometry.badgeOwner(at: point, badges: badges).map { cells[$0] }
    }

    func messageCell(at point: CGPoint, requireContentHit: Bool) -> MessageCell? {
        guard let indexPath = collectionView.indexPathForItem(at: point),
              let cell = collectionView.cellForItem(at: indexPath) as? MessageCell else { return nil }
        guard requireContentHit else { return cell }
        let local = cell.convert(point, from: collectionView)
        return cell.liftedContentFrame.insetBy(dx: -4, dy: -4).contains(local) ? cell : nil
    }

    // MARK: Horizontal pan: right on a bubble = reply, left anywhere = timestamps

    @objc private func handleHorizontalPan(_ pan: UIPanGestureRecognizer) {
        let translation = pan.translation(in: collectionView).x
        switch pan.state {
        case .began:
            // UIKit can report the travel past its slop as 0 at .began
            // (a fast flick lands its first move right on the threshold),
            // so the direction comes from the velocity shouldBegin checked.
            let velocity = pan.velocity(in: collectionView)
            if translation >= 0, velocity.x > 0, let cell = replySwipeCell(at: pan.location(in: collectionView), velocity: velocity), let model = cell.model {
                replyDragRowID = model.rowID
                replyHapticFired = false
            } else {
                replyDragRowID = nil
            }
            // Recognition already consumed some travel; apply it at once.
            updateHorizontalPan(translation, velocity: pan.velocity(in: collectionView).x)
        case .changed:
            updateHorizontalPan(translation, velocity: pan.velocity(in: collectionView).x)
        case .ended, .cancelled, .failed:
            endHorizontalPan(committed: pan.state == .ended)
        default:
            break
        }
    }

    private func updateHorizontalPan(_ translation: CGFloat, velocity: CGFloat) {
        if let rowID = replyDragRowID {
            updateReplySwipe(rowID: rowID, translation: translation, velocity: velocity)
        }
    }

    private func endHorizontalPan(committed: Bool) {
        if let rowID = replyDragRowID {
            endReplySwipe(rowID: rowID, ended: committed)
        }
    }

    // MARK: Long press

    @objc private func handleLongPress(_ press: UILongPressGestureRecognizer) {
        let point = press.location(in: collectionView)
        switch press.state {
        case .began:
            pressClaimedTouch = true
            guard pressedActions == nil,
                  let cell = messageCell(at: point, requireContentHit: true),
                  let model = cell.model else { return }
            pressStart = point
            pressBeganUptime = ProcessInfo.processInfo.systemUptime
            pressedActions = presentActions(for: model, cell: cell, mode: .menu, pressing: true)
        case .changed:
            // UIKit's click driver allows 10 pt of travel before the click.
            if hypot(point.x - pressStart.x, point.y - pressStart.y) > 10 { cancelPressedActions() }
        case .ended:
            pressLiftUptime = ProcessInfo.processInfo.systemUptime
            let held = ProcessInfo.processInfo.systemUptime - pressBeganUptime + MessagePressTiming.liftBegins
            switch MessagePressTiming.release(afterHolding: held) {
            case .open: commitPressedActions()
            case .cancel: cancelPressedActions()
            }
        case .cancelled, .failed:
            cancelPressedActions()
        default:
            break
        }
    }

    /// Held to the click timeout: the menu opens under the finger.
    @objc private func handlePressTimeout(_ press: UILongPressGestureRecognizer) {
        if press.state == .began { commitPressedActions() }
    }

    func commitPressedActions() {
        guard let overlay = pressedActions, overlay.isPressing else { return }
        pressedActions = nil
        pressOpenedMenu = true
        // The menu owns the touch now: a scroll that started under the
        // growing bubble stops.
        collectionView.panGestureRecognizer.isEnabled = false
        collectionView.panGestureRecognizer.isEnabled = true
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        showActions(overlay)
    }

    func cancelPressedActions() {
        guard let overlay = pressedActions else { return }
        pressedActions = nil
        overlay.cancelPress()
    }

    @objc private func handleDoubleTap(_ tap: UITapGestureRecognizer) {
        guard tap.state == .ended, tapMayOpenItem(tap),
              let cell = messageCell(at: tap.location(in: collectionView), requireContentHit: true),
              let model = cell.model else { return }
        presentActions(for: model, cell: cell, mode: .tapbacks)
    }

    // MARK: Taps

    @objc private func handleTap(_ tap: UITapGestureRecognizer) {
        let point = tap.location(in: collectionView)
        guard tapMayOpenItem(tap) else { return }
        // Messages keeps the Photos drawer up through taps on the transcript,
        // which do nothing while it is open (not even open a photo); the drawer
        // closes from its own drag, the field or the plus button.
        if photoDrawer != nil { return }
        // A tap away from selected bubble text clears it, and does nothing else.
        if textSelection != nil {
            if !touchBelongsToTextSelection(point) { endTextSelection() }
            return
        }
        if !isSelecting, let indexPath = collectionView.indexPathForItem(at: point), indexPath.item < rows.count,
           case let .notice(notice) = rows[indexPath.item], notice.failure != nil {
            presentNotUnsent(messageID: notice.messageID)
            return
        }
        if !isSelecting, let cell = reactionBadgeCell(at: point), let model = cell.model {
            presentActions(for: model, cell: cell, mode: .reactionDetail)
            return
        }
        guard let cell = messageCell(at: point, requireContentHit: false), let model = cell.model else {
            return
        }
        let local = cell.convert(point, from: collectionView)
        if isSelecting {
            toggleSelection(model.rowID)
            return
        }
        if let failed = cell.cellLayout?.failedBadgeFrame, failed.insetBy(dx: -10, dy: -10).contains(local) {
            presentRetry(for: model, sourceView: cell, sourceRect: failed)
            return
        }
        if let index = cell.imageViews.firstIndex(where: { !$0.isHidden && $0.bounds.contains($0.convert(point, from: collectionView)) }) {
            let media = model.message.mediaAttachments
            // A video plays (also before its poster arrives); a photo opens once it shows.
            if index < media.count, media[index].kind == .video {
                playVideo(media[index], from: cell.imageViews[index])
                return
            }
            if cell.imageViews[index].image != nil {
                presentPhotoViewer(from: cell.imageViews[index])
                return
            }
        }
        if let fileView = cell.fileViews.first(where: { !$0.isHidden && $0.bounds.contains($0.convert(point, from: collectionView)) }),
           let attachment = fileView.attachment {
            openFile(attachment, from: fileView, model: model)
            return
        }
        if handlePollTap(cell: cell, model: model, local: local) { return }
        if let caption = cell.cellLayout?.translationFrame, caption.insetBy(dx: 0, dy: -6).contains(cell.shiftable.convert(local, from: cell)) {
            store.translations.toggleOriginal(rowID: model.rowID)
            return
        }
        if let replies = cell.cellLayout?.repliesFrame, replies.contains(local) {
            openThread(rootID: model.message.id)
            return
        }
        if let replies = cell.cellLayout?.quoteRepliesFrame, replies.contains(local), let parent = model.message.replyToID {
            openThread(rootID: parent)
            return
        }
        if let quote = cell.cellLayout?.quoteFrame, quote.contains(local), let parent = model.message.replyToID {
            openThread(rootID: parent)
            return
        }
        if let textFrame = cell.cellLayout?.textFrame, textFrame.contains(local),
           let participantID: String = textAttribute(.conversationMention, in: model, at: cell.textLabel.convert(local, from: cell)) {
            presentMentionCard(participantID: participantID, at: point)
            return
        }
        if let card = cell.cellLayout?.linkCardFrame, card.contains(local), let preview = model.message.linkPreview {
            switch preview.state {
            case .tapToLoad: store.loadLinkPreview(messageID: model.message.id)
            case .loaded, .loading: UIApplication.shared.open(preview.url)
            }
            return
        }
        if let textFrame = cell.cellLayout?.textFrame, textFrame.contains(local), let url = link(in: model, at: cell.textLabel.convert(local, from: cell)) {
            if onOpenLink?(url) == true { return }
            UIApplication.shared.open(url)
        }
    }

    private func link(in model: MessageRowModel, at point: CGPoint) -> URL? {
        textAttribute(.conversationLink, in: model, at: point)
    }

    private func textAttribute<Value>(_ key: NSAttributedString.Key, in model: MessageRowModel, at point: CGPoint) -> Value? {
        let text = layoutCache.attributedText(for: model)
        guard text.length > 0 else { return nil }
        let storage = NSTextStorage(attributedString: text)
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: layoutCache.layout(for: model, width: collectionView.bounds.width, margins: transcriptMargins).textFrame?.width ?? 0, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        let index = manager.characterIndex(for: point, in: container, fractionOfDistanceBetweenInsertionPoints: nil)
        guard index < text.length else { return nil }
        return text.attribute(key, at: index, effectiveRange: nil) as? Value
    }

    private func presentRetry(for model: MessageRowModel, sourceView: UIView, sourceRect: CGRect) {
        let sheet = UIAlertController(
            title: model.message.isScheduled
                ? String(localized: "conversation.sendLater.failedTryAgain", defaultValue: "Your scheduled message was not sent. Tap “Try Again” to schedule this message.", bundle: .module)
                : String(localized: "conversation.retry.title", defaultValue: "Your message was not delivered.", bundle: .module),
            message: nil,
            preferredStyle: .actionSheet
        )
        sheet.addAction(UIAlertAction(title: String(localized: "conversation.retry.tryAgain", defaultValue: "Try Again", bundle: .module), style: .default) { [weak self] _ in
            self?.store.retry(rowID: model.rowID)
        })
        sheet.addAction(UIAlertAction(title: String(localized: "conversation.select.delete", defaultValue: "Delete", bundle: .module), style: .destructive) { [weak self] _ in
            self?.store.discardFailed(rowID: model.rowID)
        })
        sheet.addAction(UIAlertAction(title: String(localized: "conversation.retry.cancel", defaultValue: "Cancel", bundle: .module), style: .cancel))
        sheet.popoverPresentationController?.sourceView = sourceView
        sheet.popoverPresentationController?.sourceRect = sourceRect
        present(sheet, animated: true)
    }

    /// Tapping "(!) Not Unsent": Try Again while the two-minute window is
    /// open, otherwise just the explanation (ChatKit's two alerts).
    func presentNotUnsent(messageID: String) {
        guard let message = store.message(id: messageID), message.unsendFailed else { return }
        let title = String(localized: "conversation.notUnsent.title", defaultValue: "Message Not Unsent", bundle: .module)
        let alert: UIAlertController
        if store.canRetryUnsend(message) {
            alert = UIAlertController(
                title: title,
                message: String(localized: "conversation.notUnsent.retryBody", defaultValue: "The original message will still be visible.", bundle: .module),
                preferredStyle: .alert
            )
            alert.addAction(UIAlertAction(title: String(localized: "conversation.retry.cancel", defaultValue: "Cancel", bundle: .module), style: .cancel))
            let tryAgain = UIAlertAction(title: String(localized: "conversation.retry.tryAgain", defaultValue: "Try Again", bundle: .module), style: .default) { [weak self] _ in
                self?.store.retryUnsend(messageID: messageID)
            }
            alert.addAction(tryAgain)
            // The likely choice is the preferred action (bold, Return), not Cancel (HIG Alerts).
            alert.preferredAction = tryAgain
        } else {
            alert = UIAlertController(
                title: title,
                message: String(localized: "conversation.notUnsent.expiredBody", defaultValue: "Your message was not unsent. The original message will still be visible.", bundle: .module),
                preferredStyle: .alert
            )
            alert.addAction(UIAlertAction(title: String(localized: "conversation.notUnsent.ok", defaultValue: "OK", bundle: .module), style: .default))
        }
        present(alert, animated: true)
    }

    // MARK: Select mode

    func setSelecting(_ selecting: Bool, initial: String? = nil) {
        // Remember where the pressed message is so the keyboard leaving
        // doesn't carry it off screen.
        let anchorRow = initial.flatMap { indexPath(for: $0) }
        let anchorY = anchorRow.flatMap { collectionView.layoutAttributesForItem(at: $0)?.frame.minY }.map { $0 - collectionView.contentOffset.y }
        if selecting { view.endEditing(true) }
        endTextSelection()
        view.layoutIfNeeded()
        if let anchorRow, let anchorY, let frame = collectionView.layoutAttributesForItem(at: anchorRow)?.frame {
            collectionView.contentOffset.y = min(max(-collectionView.adjustedContentInset.top, frame.minY - anchorY), bottomOffset.y)
        }
        isSelecting = selecting
        selectedRowIDs = selecting ? Set([initial].compactMap { $0 }) : []
        header.setTrailingMode(selecting ? .cancel : (replyTarget != nil ? .close : .action), animated: true)
        // Messages swaps the back button for the trailing X while selecting.
        header.setBackHidden(selecting, animated: true)
        UIView.animateUnlessReduceMotion(withDuration: 0.3, delay: 0, usingSpringWithDamping: 0.9, initialSpringVelocity: 0) {
            for case let cell as MessageCell in self.collectionView.visibleCells {
                cell.setSelectionMode(selecting, selected: self.selectedRowIDs.contains(cell.model?.rowID ?? ""), animated: false)
            }
        }
        setSelectionToolbar(visible: selecting)
    }

    func toggleSelection(_ rowID: String) {
        if selectedRowIDs.contains(rowID) { selectedRowIDs.remove(rowID) } else { selectedRowIDs.insert(rowID) }
        for tag in [Self.selectionTrashTag, Self.selectionForwardTag] {
            (view.viewWithTag(tag) as? UIButton)?.isEnabled = !selectedRowIDs.isEmpty
        }
        if let indexPath = indexPath(for: rowID), let cell = collectionView.cellForItem(at: indexPath) as? MessageCell {
            cell.setSelectionMode(true, selected: selectedRowIDs.contains(rowID), animated: true)
        }
    }

    /// Messages' select-mode bar: the composer gives way to two glass circles,
    /// Delete at the leading edge and Forward at the trailing edge (48 pt,
    /// centers 52 pt in from each side, 4 pt above the composer's center line;
    /// measured on iOS 26.5 Messages at 402 and 440 pt). The glyphs are bar
    /// button defaults (17 pt regular: trash 19 x 20.67 pt).
    private func setSelectionToolbar(visible: Bool) {
        let tag = 4242
        if visible {
            guard view.viewWithTag(tag) == nil else { return }
            let bar = SelectionToolbarView()
            bar.tag = tag
            let size = Self.selectionButtonSize
            let trash = makeSelectionButton(
                symbol: "trash",
                label: String(localized: "conversation.select.delete", defaultValue: "Delete", bundle: .module),
                tag: Self.selectionTrashTag
            ) { [weak self] button in self?.confirmDeleteSelection(from: button) }
            let forward = makeSelectionButton(
                symbol: "arrowshape.turn.up.forward",
                label: String(localized: "conversation.select.forward", defaultValue: "Forward", bundle: .module),
                tag: Self.selectionForwardTag
            ) { [weak self] _ in self?.forwardSelection() }
            let width = view.bounds.width
            let centerY = composerContainer.convert(CGPoint(x: 0, y: composerContainer.bounds.midY), to: view).y - 4
            bar.frame = CGRect(x: 0, y: centerY - size / 2, width: width, height: size)
            bar.autoresizingMask = [.flexibleWidth]
            bar.leadingButton = trash
            bar.trailingButton = forward
            bar.buttonSize = size
            bar.centerInset = Self.selectionButtonCenterInset
            bar.placeButtons(safe: transcriptSafeSides)
            // Without a New Message to hand the draft to, there is no Forward.
            forward.isHidden = onForward == nil
            bar.addSubview(trash)
            bar.addSubview(forward)
            bar.alpha = 0
            view.addSubview(bar)
            // motion: allow crossfade, the Reduce Motion form
            UIView.animate(withDuration: 0.25) {
                bar.alpha = 1
                self.composerContainer.alpha = 0
            }
        } else if let bar = view.viewWithTag(tag) {
            // motion: allow crossfade, the Reduce Motion form
            UIView.animate(withDuration: 0.25) {
                bar.alpha = 0
                self.composerContainer.alpha = 1
            } completion: { _ in bar.removeFromSuperview() }
        }
    }

    private static let selectionButtonSize: CGFloat = 48
    private static let selectionButtonCenterInset: CGFloat = 52

    /// One glass circle holding a symbol button.
    private func makeSelectionButton(symbol: String, label: String, tag: Int, action: @escaping (UIButton) -> Void) -> UIView {
        let glass = makeGlassView(cornerRadius: Self.selectionButtonSize / 2, interactive: true)
        glass.frame = CGRect(x: 0, y: 0, width: Self.selectionButtonSize, height: Self.selectionButtonSize)
        let button = UIButton(type: .system)
        button.setImage(UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .regular)), for: .normal)
        button.tintColor = .label
        button.accessibilityLabel = label
        button.tag = tag
        button.isEnabled = !selectedRowIDs.isEmpty
        button.addAction(UIAction { [weak button] _ in
            guard let button else { return }
            action(button)
        }, for: .touchUpInside)
        button.frame = glass.contentView.bounds
        button.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        glass.contentView.addSubview(button)
        return glass
    }

    static let selectionTrashTag = 4243
    static let selectionForwardTag = 4244

    /// Messages asks before deleting: one destructive "Delete N Messages"
    /// action, then the rows collapse and select mode ends.
    private func confirmDeleteSelection(from source: UIView) {
        let doomed = selectedRowIDs
        guard !doomed.isEmpty else { return }
        let title = doomed.count == 1
            ? String(localized: "conversation.select.deleteOne", defaultValue: "Delete Message", bundle: .module)
            : String(format: String(localized: "conversation.select.deleteMany", defaultValue: "Delete %lld Messages", bundle: .module), doomed.count)
        let sheet = UIAlertController(title: nil, message: nil, preferredStyle: .actionSheet)
        sheet.addAction(UIAlertAction(title: title, style: .destructive) { [weak self] _ in
            self?.deleteSelection(doomed)
        })
        sheet.addAction(UIAlertAction(title: String(localized: "conversation.retry.cancel", defaultValue: "Cancel", bundle: .module), style: .cancel))
        sheet.popoverPresentationController?.sourceView = source
        sheet.popoverPresentationController?.sourceRect = source.bounds
        present(sheet, animated: true)
    }

    /// Select mode's confirmed delete: select mode ends and the rows collapse
    /// together (neighbors regroup in the same animation).
    func deleteSelection(_ rowIDs: Set<String>) {
        setSelecting(false)
        store.deleteLocally(rowIDs: rowIDs)
    }

    /// Forward: select mode ends and New Message opens with the picked
    /// messages, in transcript order.
    func forwardSelection() {
        let picked = rows.compactMap { row -> ConversationMessage? in
            guard case let .message(model) = row, selectedRowIDs.contains(model.rowID) else { return nil }
            return model.message
        }
        let draft = ConversationForwardDraft(messages: picked)
        guard !draft.isEmpty else { return }
        setSelecting(false)
        // The host opens New Message with the draft (see ConversationLabView).
        onForward?(draft)
    }
}

/// Lets touches between the two select-mode circles reach the transcript.
/// Places them from its own safe area, each inside its own side (a Duo's
/// vertical system bar is on one side only, and can move while it shows).
private final class SelectionToolbarView: UIView {
    weak var leadingButton: UIView?
    weak var trailingButton: UIView?
    var buttonSize: CGFloat = 0
    var centerInset: CGFloat = 0

    func placeButtons(safe: ConversationSideInsets) {
        let frames = ConversationSelectionBarGeometry.buttonFrames(width: bounds.width, size: buttonSize, centerInset: centerInset, safe: safe)
        leadingButton?.frame = frames.leading
        trailingButton?.frame = frames.trailing
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        placeButtons(safe: ConversationSideInsets(left: safeAreaInsets.left, right: safeAreaInsets.right))
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        setNeedsLayout()
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let view = super.hitTest(point, with: event)
        return view === self ? nil : view
    }
}

extension MessageCell {
    /// Select mode: content slides right to reveal a leading selection circle.
    func setSelectionMode(_ selecting: Bool, selected: Bool, animated: Bool) {
        // Outside select mode a row that never showed a circle needs none. Every row a scroll
        // brought in used to make one, with its symbol image, to hide it (stack samples of a
        // late frame, 2026-12-10).
        if !selecting, contentView.viewWithTag(77) == nil {
            if selectionShift != 0 { selectionShift = 0 }
            return
        }
        let circle: UIImageView
        if let existing = contentView.viewWithTag(77) as? UIImageView {
            circle = existing
        } else {
            circle = UIImageView()
            circle.tag = 77
            circle.contentMode = .scaleAspectFit
            contentView.addSubview(circle)
        }
        let apply = {
            let symbol = selected ? "checkmark.circle.fill" : "circle"
            circle.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 22, weight: .regular))
            circle.tintColor = selected ? .systemBlue : .tertiaryLabel
            let frame = self.liftedContentFrame
            circle.frame = CGRect(x: ConversationTranscriptColumns.selectionCircleX(selecting: selecting, safeLeft: self.safeSides.left), y: frame.midY - 13, width: 26, height: 26)
            circle.alpha = selecting ? 1 : 0
            let isOutgoing = self.model?.isOutgoing ?? false
            // Incoming content makes room for the circle; outgoing stays put.
            self.selectionShift = selecting && !isOutgoing ? 42 : 0
        }
        if animated {
            UIView.animateUnlessReduceMotion(withDuration: 0.3, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0, animations: apply)
        } else {
            apply()
        }
    }
}
#endif
