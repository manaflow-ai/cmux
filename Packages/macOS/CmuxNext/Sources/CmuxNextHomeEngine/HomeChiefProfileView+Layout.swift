import AppKit
import CmuxNextDesign
import CmuxNextHome

/// The profile's column:
/// - In the V3 popover (`settings != nil`): pinned centered header, 2-segment `Controls | Computer`
///   switcher, scrollable body (`settings` / `computerPane`), and pinned hairlined `More settings ↗` footer.
/// - On the expanded computer page (`settings == nil`): large avatar, name, `Details | Computer` tabs,
///   16:10 computer screen, and top-right close button.
extension HomeChiefProfileView {
    func buildColumn() {
        avatar.isEnabled = settings != nil  // the popover's avatar is the card's: a click changes the picture
        buildGateBox()
        computerPane.orientation = .vertical
        computerPane.alignment = .centerX
        computerPane.spacing = settings == nil ? Metrics.space4 : 9
        for view in [computer, gateBox, controlBar] as [NSView] { computerPane.addArrangedSubview(view) }
        for view in [computer, gateBox, controlBar] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            view.widthAnchor.constraint(equalTo: computerPane.widthAnchor).isActive = true
        }
        if let settings {
            buildPopoverLayout(settings: settings)
        } else {
            buildExpandedLayout()
        }
    }

    private func buildPopoverLayout(settings: HomeChiefSettingsView) {
        let chrome = settings.detachChrome()
        let header = chrome.header
        let footer = chrome.footer
        header.translatesAutoresizingMaskIntoConstraints = false
        footer.translatesAutoresizingMaskIntoConstraints = false

        let tabsWrap = NSView()
        tabsWrap.translatesAutoresizingMaskIntoConstraints = false
        tabs.translatesAutoresizingMaskIntoConstraints = false
        tabsWrap.addSubview(tabs)
        NSLayoutConstraint.activate([
            tabs.topAnchor.constraint(equalTo: tabsWrap.topAnchor),
            tabs.leadingAnchor.constraint(equalTo: tabsWrap.leadingAnchor, constant: Self.popoverHorizontalInset),
            tabs.trailingAnchor.constraint(equalTo: tabsWrap.trailingAnchor, constant: -Self.popoverHorizontalInset),
            tabs.bottomAnchor.constraint(equalTo: tabsWrap.bottomAnchor, constant: -8),
        ])

        popoverHeader = header
        popoverTabsWrap = tabsWrap
        popoverFooter = footer

        column.orientation = .vertical
        column.alignment = .centerX
        column.spacing = 0
        column.translatesAutoresizingMaskIntoConstraints = false
        column.addArrangedSubview(computerPane)
        column.addArrangedSubview(settings)

        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(column)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = document
        scroll.translatesAutoresizingMaskIntoConstraints = false

        addSubview(header)
        addSubview(tabsWrap)
        addSubview(scroll)
        addSubview(footer)
        addSubview(closeButton)
        closeButton.isHidden = true

        computerPane.translatesAutoresizingMaskIntoConstraints = false
        let clip = scroll.contentView
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor),
            header.leadingAnchor.constraint(equalTo: leadingAnchor),
            header.trailingAnchor.constraint(equalTo: trailingAnchor),
            tabsWrap.topAnchor.constraint(equalTo: header.bottomAnchor),
            tabsWrap.leadingAnchor.constraint(equalTo: leadingAnchor),
            tabsWrap.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: tabsWrap.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: footer.topAnchor),
            footer.leadingAnchor.constraint(equalTo: leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: bottomAnchor),
            document.topAnchor.constraint(equalTo: clip.topAnchor),
            document.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            document.widthAnchor.constraint(equalTo: clip.widthAnchor),
            column.topAnchor.constraint(equalTo: document.topAnchor, constant: Self.popoverBodyTop),
            column.centerXAnchor.constraint(equalTo: document.centerXAnchor),
            column.widthAnchor.constraint(equalToConstant: HomeChiefSettingsView.width),
            document.bottomAnchor.constraint(equalTo: column.bottomAnchor, constant: Self.popoverBodyBottom),
            computerPane.widthAnchor.constraint(equalTo: column.widthAnchor, constant: -2 * Self.popoverHorizontalInset),
            closeButton.centerYAnchor.constraint(equalTo: topAnchor, constant: Self.closeCenterY),
            closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.closeInset),
        ])
    }

    private func buildExpandedLayout() {
        nameLabel.font = Typography.system(size: TypeScale.title, weight: TypeScale.regular)
        nameLabel.alignment = .center
        nameLabel.lineBreakMode = .byTruncatingTail
        placeLabel.font = Typography.body
        placeLabel.ink = .secondary
        placeLabel.alignment = .center
        let allSettings = HomeChiefFooterButton(title: HomeEngineStrings.moreSettings, target: self, action: #selector(openSettings))
        details.orientation = .vertical
        details.alignment = .centerX
        details.spacing = Metrics.space2
        details.addArrangedSubview(placeLabel)
        details.addArrangedSubview(allSettings)

        column.orientation = .vertical
        column.alignment = .centerX
        column.spacing = 0
        for view in [avatar, nameLabel, tabs, details, computerPane] as [NSView] { column.addArrangedSubview(view) }
        column.setCustomSpacing(Self.nameGap, after: avatar)
        column.setCustomSpacing(Self.tabsGap, after: nameLabel)
        column.setCustomSpacing(Self.tabsGap, after: tabs)
        column.translatesAutoresizingMaskIntoConstraints = false

        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(column)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = document
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        addSubview(closeButton)
        closeButton.isHidden = false

        for view in [nameLabel, details, computerPane] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            view.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        }
        let clip = scroll.contentView
        let ratio = gateBox.heightAnchor.constraint(equalTo: gateBox.widthAnchor, multiplier: 10.0 / 16.0)
        ratio.priority = .defaultHigh
        let fits = column.widthAnchor.constraint(lessThanOrEqualTo: document.widthAnchor, constant: -32)
        fits.priority = .required
        let fitsHeight = column.widthAnchor.constraint(lessThanOrEqualToConstant: Self.expandedWidth(height: bounds.height))
        fitsHeight.priority = .defaultHigh
        heightFit = fitsHeight
        let wide = column.widthAnchor.constraint(equalTo: document.widthAnchor, constant: -32)
        wide.priority = NSLayoutConstraint.Priority(NSLayoutConstraint.Priority.defaultHigh.rawValue - 1)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            document.topAnchor.constraint(equalTo: clip.topAnchor),
            document.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            document.widthAnchor.constraint(equalTo: clip.widthAnchor),
            column.topAnchor.constraint(equalTo: document.topAnchor, constant: topInset),
            column.centerXAnchor.constraint(equalTo: document.centerXAnchor),
            document.bottomAnchor.constraint(equalTo: column.bottomAnchor, constant: Self.bottomInset),
            closeButton.centerYAnchor.constraint(equalTo: topAnchor, constant: Self.closeCenterY),
            closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.closeInset),
            ratio,
            fits,
            fitsHeight,
            wide,
        ])
    }

    private func buildGateBox() {
        gateBox.wantsLayer = true
        gateBox.layer?.cornerRadius = HomeChiefComputerSection.screenCorner
        gateBox.layer?.cornerCurve = .continuous

        gateIconBox.wantsLayer = true
        gateIconBox.layer?.cornerRadius = Metrics.buttonCornerRadius
        gateIconBox.layer?.cornerCurve = .continuous
        gateIconBox.translatesAutoresizingMaskIntoConstraints = false
        gateGlyph.image = NSImage(systemSymbolName: "desktopcomputer", accessibilityDescription: nil)
        gateGlyph.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: settings == nil ? 24 : 15, weight: TypeScale.regular)
        gateGlyph.setAccessibilityElement(false)
        gateGlyph.translatesAutoresizingMaskIntoConstraints = false
        gateIconBox.addSubview(gateGlyph)
        let iconSide: CGFloat = settings == nil ? 48 : 34
        NSLayoutConstraint.activate([
            gateIconBox.widthAnchor.constraint(equalToConstant: iconSide),
            gateIconBox.heightAnchor.constraint(equalToConstant: iconSide),
            gateGlyph.centerXAnchor.constraint(equalTo: gateIconBox.centerXAnchor),
            gateGlyph.centerYAnchor.constraint(equalTo: gateIconBox.centerYAnchor),
        ])

        gateLabel.font = Typography.system(size: settings == nil ? TypeScale.field : TypeScale.detail, weight: TypeScale.regular)
        gateLabel.ink = .secondary
        gateLabel.alignment = .center
        gateButton.target = self
        gateButton.action = #selector(gateAction)
        gateButton.setAccessibilityIdentifier("cmux.home.chief.computer.gate")
        gateMoveButton.target = self
        gateMoveButton.action = #selector(moveToCloud)
        gateMoveButton.setAccessibilityIdentifier("cmux.home.chief.computer.gate.move")
        let buttons = NSStackView(views: [gateButton, gateMoveButton])
        buttons.orientation = .horizontal
        buttons.spacing = 7
        let note = NSStackView(views: [gateIconBox, gateLabel, buttons])
        note.orientation = .vertical
        note.alignment = .centerX
        note.spacing = 10
        note.translatesAutoresizingMaskIntoConstraints = false
        gateBox.addSubview(note)
        NSLayoutConstraint.activate([
            note.centerXAnchor.constraint(equalTo: gateBox.centerXAnchor),
            note.centerYAnchor.constraint(equalTo: gateBox.centerYAnchor),
            note.widthAnchor.constraint(equalTo: gateBox.widthAnchor, constant: -32),
        ])
        if settings != nil {
            NSLayoutConstraint.activate([
                note.topAnchor.constraint(equalTo: gateBox.topAnchor, constant: 20),
                gateBox.bottomAnchor.constraint(equalTo: note.bottomAnchor, constant: 20),
            ])
        }
        gateLabel.preferredMaxLayoutWidth = (settings == nil ? Self.expandedNoteWidth : Self.columnWidth) - 32
    }

    /// Applies the V3 gate card surface, subtle hairline border, and icon tile fill in the active theme scope.
    func applyGateFill() {
        let scale = window?.backingScaleFactor ?? 2
        let hairline = Metrics.lineWidth(1 / scale)
        performWithTheme {
            gateBox.layer?.backgroundColor = (settings == nil ? Palette.hoverFill : Palette.groupFill).cgColor
            gateBox.layer?.borderColor = settings == nil ? nil : Palette.paneBorder.cgColor
            gateBox.layer?.borderWidth = settings == nil ? 0 : hairline
            gateIconBox.layer?.backgroundColor = Palette.hoverFill.cgColor
            gateIconBox.layer?.borderColor = Palette.paneBorder.cgColor
            gateIconBox.layer?.borderWidth = hairline
            gateGlyph.contentTintColor = Palette.textSecondary
        }
    }

    @objc private func gateAction() {
        switch shownGate {
        case .paywall: onUpgrade()
        case .notSetUp, .noComputer: provision()
        // No button: the plan is read again on its own (``followPlanRead(_:)``); a stray press moves nothing.
        case .planUnreadable: break
        default: onMoveToCloud()
        }
    }

    @objc private func moveToCloud() { onMoveToCloud() }
}

/// The scroll view's document: rows from the top.
private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
