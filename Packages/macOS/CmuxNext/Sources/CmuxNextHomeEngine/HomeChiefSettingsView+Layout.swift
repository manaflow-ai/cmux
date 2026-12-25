public import AppKit
import CmuxNextDaemon
import CmuxNextDesign
import Foundation

/// The settings card's V3 header, sections, rows and footer (`HomeChiefSettingsView`).
extension HomeChiefSettingsView {
    // MARK: Layout

    func buildContents() {
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = Metrics.space1
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        let topConstraint = stack.topAnchor.constraint(equalTo: topAnchor)
        let bottomConstraint = stack.bottomAnchor.constraint(equalTo: bottomAnchor)
        stackTopConstraint = topConstraint
        stackBottomConstraint = bottomConstraint
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.width),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.inset),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.inset),
            topConstraint,
            bottomConstraint,
        ])
        buildHeader()
        addFullWidth(headerView)
        failure.font = Typography.caption
        failure.ink = .danger
        failure.preferredMaxLayoutWidth = Self.width - 2 * Self.inset - 16
        failure.isHidden = true
        let failureWrap = HomeChiefQuietRowView.inset(failure, horizontal: 8, top: 2, bottom: 4)
        failureContainer = failureWrap
        addFullWidth(failureWrap)
        for tab in HomeChiefProfileTab.allCases {
            let section = sections[tab]
            section.orientation = .vertical
            section.alignment = .leading
            section.spacing = 2
            section.setAccessibilityIdentifier("cmux.home.chief.section.\(tab.rawValue)")
            addFullWidth(section)
        }
        sections[.details].isHidden = true
        filling = .settings
        addEngineCard()
        addPrimaryRow(to: quickRows)
        addFullWidth(quickRows)
        sections[.settings].setCustomSpacing(Self.cardGap, after: quickRows)
        addFullWidth(connectionsDivider)
        connections.onResize = { [weak self] in
            self?.syncDividers()
            self?.onResize()
        }
        addFullWidth(connections)
        addFullWidth(automationsDivider)
        addFullWidth(automationsHeader)
        automationRows.onAction = { [weak self] id, action in self?.changeAutomation(id, action) }
        addFullWidth(automationRows)
        showsAutomations = false
        filling = .computer
        addComputerRow()
        filling = nil
        addFullWidth(footerBar)
        syncDividers()
        showHarnessRow()
    }

    /// Adds `view` across the card, to the tab section being built (``filling``), else to the card.
    func addFullWidth(_ view: NSView) {
        let target = filling.map { sections[$0] } ?? stack
        view.translatesAutoresizingMaskIntoConstraints = false
        target.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: target.widthAnchor).isActive = true
    }

    /// Centered header, as Messages' info panel draws its contact: a 56 pt avatar, the bold name (a click
    /// edits it inline), and quiet single-line host subtitle.
    func buildHeader() {
        avatarButton.target = self
        avatarButton.action = #selector(showPictureMenu)
        avatarButton.setAccessibilityLabel(HomeEngineStrings.changePicture)
        avatarButton.themedToolTip = HomeEngineStrings.changePicture
        // A picture dropped on the avatar is chosen as Choose Picture… chooses one.
        avatarButton.onDropPicture = { [weak self] in self?.editPicture($0) }

        nameField.target = self
        nameField.action = #selector(renamed)
        nameField.cell?.sendsActionOnEndEditing = true
        nameField.setAccessibilityLabel(HomeEngineStrings.name)
        nameField.placeholderString = HomeEngineStrings.name
        nameField.font = HomeChiefNameControl.font
        nameField.alignment = .center
        nameField.delegate = nameFieldDelegate
        nameFieldDelegate.onReturn = { [weak self] in
            self?.commitName()
            self?.commitEditing()
        }
        nameFieldDelegate.onCancel = { [weak self] in
            guard let self else { return }
            nameField.abortEditing()
            show(shownName)
            nameControl.setEditing(false)
        }
        nameFieldDelegate.onEndEditing = { [weak self] in
            self?.nameControl.setEditing(false)
        }
        nameControl.nameBox.onEditingChange = { [weak self] editing in
            self?.nameControl.setEditing(editing)
        }
        nameControl.onClickOutside = { [weak self] in
            self?.commitEditing()
        }

        place.font = Typography.system(size: TypeScale.detail, weight: TypeScale.regular)
        place.ink = .secondary
        place.lineBreakMode = .byTruncatingTail
        place.maximumNumberOfLines = 1
        place.stringValue = HomeEngineStrings.runsHere

        hostSeparator.font = Typography.system(size: TypeScale.detail, weight: TypeScale.regular)
        hostSeparator.ink = .tertiary
        hostSeparator.isHidden = true
        hostSeparator.setAccessibilityElement(false)

        hostSwitch.textFont = Typography.system(size: TypeScale.detail, weight: TypeScale.regular)
        hostSwitch.ink = .secondary
        hostSwitch.isHidden = true
        hostSwitch.setAccessibilityIdentifier("cmux.home.chief.switchHost")

        let hostLine = NSStackView(views: [place, hostSeparator, hostSwitch])
        hostLine.orientation = .horizontal
        hostLine.alignment = .centerY
        hostLine.spacing = 5
        hostLine.translatesAutoresizingMaskIntoConstraints = false

        headerView.orientation = .vertical
        headerView.alignment = .centerX
        headerView.spacing = 0
        headerView.edgeInsets = NSEdgeInsets(top: 18, left: 14, bottom: 10, right: 14)
        headerView.translatesAutoresizingMaskIntoConstraints = false
        for view in [avatarButton, nameControl, hostLine] as [NSView] {
            headerView.addArrangedSubview(view)
        }
        headerView.setCustomSpacing(8, after: avatarButton)
        headerView.setCustomSpacing(1, after: nameControl)
        NSLayoutConstraint.activate([
            nameControl.widthAnchor.constraint(equalTo: headerView.widthAnchor, constant: -28),
            hostLine.widthAnchor.constraint(lessThanOrEqualTo: headerView.widthAnchor, constant: -28),
        ])
    }

    /// The engine's card (Harness, Model, Effort, Speed) and the harness hint under it as its footnote.
    func addEngineCard() {
        for (button, label) in [(harness, HomeEngineStrings.harness), (model, HomeEngineStrings.model), (effort, HomeEngineStrings.effort),
                                (speed, HomeEngineStrings.speed), (compactor, HomeEngineStrings.memorySummaries)] {
            button.target = self
            button.action = #selector(picked(_:))
            button.setAccessibilityLabel(label)
            engineCard.add(HomeChiefQuietRowView.card(title: label, control: button))
        }
        speed.superview?.isHidden = true
        compactor.setAccessibilityIdentifier("cmux.home.chief.memorySummaries")
        compactor.superview?.isHidden = true
        // The hint is the card's footnote, under it, as a form's footer sits under its group.
        let labelInset = HomeChiefFormGroup.listHairlineInset
        harnessHint.font = Typography.caption
        harnessHint.ink = .secondary
        harnessHint.isHidden = true
        harnessHint.setAccessibilityIdentifier("cmux.home.chief.harnessHint")
        harnessHint.preferredMaxLayoutWidth = Self.width - 2 * Self.inset - 2 * labelInset
        let hintWrap = HomeChiefQuietRowView.inset(harnessHint, horizontal: labelInset, top: 0, bottom: 0)
        harnessHintContainer = hintWrap
        let engineBlock = NSStackView(views: [engineCard, hintWrap])
        engineBlock.orientation = .vertical
        engineBlock.alignment = .leading
        engineBlock.spacing = 6
        for view in [engineCard, hintWrap] {
            view.widthAnchor.constraint(equalTo: engineBlock.widthAnchor).isActive = true
        }
        addFullWidth(engineBlock)
        sections[.settings].setCustomSpacing(Self.cardGap, after: engineBlock)
    }

    /// Detaches the header and footer so ``HomeChiefProfileView`` pins them above and below the scroll view.
    func detachChrome() -> (header: NSView, footer: NSView) {
        stack.removeArrangedSubview(headerView)
        headerView.removeFromSuperview()
        stack.removeArrangedSubview(footerBar)
        footerBar.removeFromSuperview()
        stackTopConstraint?.constant = 0
        stackBottomConstraint?.constant = 0
        return (headerView, footerBar)
    }

    /// Keeps section hairlines synchronized so no orphan divider ever shows when a section is empty.
    func syncDividers() {
        quickRows.hideWhenEmpty()
        connectionsDivider.isHidden = connections.isHidden
        automationsDivider.isHidden = !showsAutomations
    }

    /// A section's title: secondary ink, the header weight.
    static func sectionHeader(_ title: String) -> NSView {
        let label = ThemedLabel(labelWithString: title)
        label.font = Typography.header
        label.ink = .secondary
        return label
    }

    /// The label column's width: the card's rows less the picker column and the gap between them.
    static let labelWidth: CGFloat = width - 2 * inset - pickerWidth - labelGap
    static let labelGap: CGFloat = 8

    /// One settings row of the card's two columns (kept for legacy subviews such as Computer/Reactions).
    static func row(_ title: String, _ control: NSView, fills: Bool? = nil) -> NSView {
        let label = ThemedLabel(wrappingLabelWithString: title)
        label.font = Typography.body
        label.preferredMaxLayoutWidth = labelWidth
        label.translatesAutoresizingMaskIntoConstraints = false
        let cell = NSView()
        cell.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(label)
        let line = min(control.fittingSize.height, Metrics.controlHeight)
        let labelLine = NSLayoutManager().defaultLineHeight(for: Typography.body)
        NSLayoutConstraint.activate([
            cell.widthAnchor.constraint(equalToConstant: labelWidth),
            label.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
            label.trailingAnchor.constraint(equalTo: cell.trailingAnchor),
            label.topAnchor.constraint(equalTo: cell.topAnchor, constant: max(0, ((line - labelLine) / 2).rounded())),
            label.bottomAnchor.constraint(equalTo: cell.bottomAnchor),
        ])
        control.translatesAutoresizingMaskIntoConstraints = false
        let row = NSStackView(views: [cell, control])
        row.orientation = .horizontal
        row.alignment = .top
        row.spacing = labelGap
        if fills ?? (control is NSPopUpButton || control is ThemedFieldBox) {
            control.trailingAnchor.constraint(equalTo: row.trailingAnchor).isActive = true
        } else {
            let spacer = NSView()
            spacer.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
            row.addArrangedSubview(spacer)
        }
        return row
    }

    static func footnote(_ text: String) -> ThemedLabel {
        let label = ThemedLabel(wrappingLabelWithString: text)
        label.font = Typography.caption
        label.ink = .tertiary
        return label
    }

    /// Adds a switch row to the quick controls' card. Bubble Style and Chat Colors are cut from the V3
    /// minimal popover and remain in full Settings > Chief.
    public func addAppearanceRow(_ title: String, control: NSView) {
        guard control is NSSwitch else { return }
        let row = HomeChiefQuietRowView.card(title: title, control: control)
        let insertIndex = quickRows.arrangedSubviews.firstIndex(where: { $0 === primaryRowView }) ?? quickRows.arrangedSubviews.count
        quickRows.insert(row, at: insertIndex)
        syncDividers()
        onResize()
    }

    /// Whether diagnostics show (cut from the V3 popover).
    var showsDiagnostics: Bool { false }
}
