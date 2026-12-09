import AppKit
import CmuxNextDesign

extension AddDeviceView {
    // MARK: Enter Pairing Code Subview

    func buildEnterCode(in body: NSStackView, width: CGFloat) {
        let group = NSStackView()
        group.orientation = .vertical
        group.alignment = .leading
        group.spacing = 6
        group.translatesAutoresizingMaskIntoConstraints = false

        let caption = makeLabel(AddDeviceStrings.codeFieldLabel, font: Typography.cardButton, ink: .primary, width: width)
        group.addArrangedSubview(caption)

        let input = ThemedTextField(string: model.pairingCode)
        input.font = Typography.cardMonospaced(TypeScale.Base.body, weight: TypeScale.emphasis)
        input.placeholderString = AddDeviceStrings.codePlaceholder
        input.delegate = self
        input.setAccessibilityIdentifier("cmux.addDevice.code.input")
        input.setAccessibilityLabel(AddDeviceStrings.codeFieldLabel)
        pairingCodeField = input

        let box = CmuxDialogFieldBox(field: input, height: Self.codeFieldHeight)
        box.widthAnchor.constraint(equalToConstant: width).isActive = true
        group.addArrangedSubview(box)
        body.addArrangedSubview(group)

        if let error = model.pairingCodeError {
            let line = makeDangerLabel(error, font: Typography.cardCaption, width: width)
            line.setAccessibilityIdentifier("cmux.addDevice.code.error")
            body.addArrangedSubview(line)
        }
    }

    func makeContinueCodeButton() -> CmuxDialogButtonView {
        let spec = CmuxDialogButton(id: "enterCode", title: AddDeviceStrings.codeContinue, role: .default)
        let view = CmuxDialogButtonView(spec, hint: nil, keycap: false, target: self, action: #selector(continueCodePressed(_:)))
        view.setButtonHeight(Self.footerButtonHeight)
        view.isEnabled = model.isPairingCodeComplete
        view.setAccessibilityIdentifier("cmux.addDevice.button.enterCode")
        pairingCodeContinueButton = view
        return view
    }

    // MARK: Install on a New Device Subview

    func buildInstallNewDevice(in body: NSStackView, width: CGFloat) {
        let picker = AddDevicePlatformPicker(selected: model.platform) { [weak self] platform in
            self?.model.choose(platform)
        }
        body.addArrangedSubview(picker)

        if let line = model.platform.setupLine {
            body.addArrangedSubview(AddDeviceCommandWell(command: line, width: width,
                                                         accessibilityID: "cmux.addDevice.setupLine"))
        }
        body.addArrangedSubview(makeLabel(AddDeviceStrings.installNote(model.platform),
                                          font: Typography.cardBody, ink: .secondary, width: width))
        // A computer the person already reaches with an ssh key needs no setup line: add it by name
        // (HQ #4877 break 5; the card lands here when the network lists nothing to add).
        if model.offersOtherComputer {
            body.addArrangedSubview(makeLabel(AddDeviceStrings.otherComputerHint, font: Typography.cardCaption,
                                              ink: .tertiary, width: width))
            body.addArrangedSubview(footerButton(.otherComputer, title: AddDeviceStrings.button(.otherComputer, copied: false),
                                                 role: .normal, id: "cmux.addDevice.button.otherComputer"))
        }
    }

    // MARK: Network / SSH Subview (when opened explicitly via way: .network)

    func buildNetwork(in body: NSStackView, width: CGFloat) {
        // Said before Add: enroll signs in with an ssh key, so a password-only computer would fail only on
        // the reach row (HQ #4877 break 6).
        body.addArrangedSubview(makeLabel(AddDeviceStrings.sshKeyHint, font: Typography.cardCaption, ink: .tertiary, width: width))
        switch model.candidates {
        case .loading:
            body.addArrangedSubview(waitingRow(AddDeviceStrings.networkLoading, width: width))
        case .unavailable:
            body.addArrangedSubview(makeLabel(AddDeviceStrings.networkUnavailable, font: Typography.cardBody,
                                              ink: .secondary, width: width))
        case .loaded:
            if let problem = model.networkProblem {
                body.addArrangedSubview(AddDeviceStatusBanner(text: problem, tone: .danger, width: width))
                if model.canInstallTailscale {
                    body.addArrangedSubview(footerButton(.installTailscale,
                                                         title: AddDeviceStrings.button(.installTailscale, copied: false),
                                                         role: .normal, id: "cmux.addDevice.button.installTailscale"))
                }
                if !model.available.isEmpty { body.addArrangedSubview(networkList(model.available, width: width)) }
            } else if model.available.isEmpty {
                body.addArrangedSubview(makeLabel(AddDeviceStrings.networkEmpty, font: Typography.cardBody,
                                                  ink: .secondary, width: width))
            } else {
                body.addArrangedSubview(networkList(model.available, width: width))
            }
        }
    }

    private func networkList(_ computers: [DeviceListing.Available], width: CGFloat) -> NSView {
        let rows = computers.map { networkRow($0, width: width) }
        let card = AddDeviceActionCard(rows: rows, width: width)
        let rowHeight: CGFloat = 44
        let contentHeight = CGFloat(computers.count) * rowHeight
        guard contentHeight > Self.listMaxHeight else {
            card.setAccessibilityIdentifier("cmux.addDevice.network.list")
            return card
        }
        let scroll = OverlayScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let document = AddDeviceFlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(card)
        scroll.documentView = document
        NSLayoutConstraint.activate([
            card.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            card.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            card.topAnchor.constraint(equalTo: document.topAnchor),
            card.bottomAnchor.constraint(equalTo: document.bottomAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            scroll.widthAnchor.constraint(equalToConstant: width),
            scroll.heightAnchor.constraint(equalToConstant: Self.listMaxHeight),
        ])
        scroll.setAccessibilityIdentifier("cmux.addDevice.network.list")
        return scroll
    }

    private func networkRow(_ computer: DeviceListing.Available, width: CGFloat) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.spacing = Metrics.space2
        row.alignment = .centerY
        row.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        row.translatesAutoresizingMaskIntoConstraints = false

        let name = makeLabel(computer.name, font: Typography.cardTitle, ink: .primary, width: nil)
        name.lineBreakMode = .byTruncatingMiddle
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        row.addArrangedSubview(name)

        let detail = (computer.fromSSHConfig ? [AddDeviceStrings.sshConfig]
            : [computer.os, computer.mine ? AddDeviceStrings.yours : nil].compactMap { $0 }).filter { !$0.isEmpty }
        if !detail.isEmpty {
            let meta = makeLabel(detail.joined(separator: " · "), font: Typography.cardCaption, ink: .tertiary, width: nil)
            meta.lineBreakMode = .byTruncatingTail
            row.addArrangedSubview(meta)
        }

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        row.addArrangedSubview(spacer)

        let add = footerButton(.pick(computer), title: AddDeviceStrings.button(.pick(computer), copied: false),
                               role: .normal, id: "cmux.addDevice.add.\(computer.name)")
        add.setButtonHeight(26 * Typography.userScale)
        row.addArrangedSubview(add)
        row.widthAnchor.constraint(equalToConstant: width).isActive = true
        row.setAccessibilityElement(true)
        row.setAccessibilityLabel("\(computer.name), \(detail.joined(separator: ", "))")
        return row
    }

    static func name(_ action: AddDeviceAction) -> String {
        switch action {
        case .pick: "add"
        case .otherComputer: "otherComputer"
        case .newCloudMachine: "newCloudMachine"
        case .enterCode: "enterCode"
        case .installTailscale: "installTailscale"
        case .copyLine: "copyLine"
        case .copyJoinLine: "copyJoinLine"
        case .makeJoinLine: "makeJoinLine"
        case .newJoinLine: "newJoinLine"
        case .signIn: "signIn"
        case .pairAnotherMachine: "pairAnotherMachine"
        case .toggleAdvanced: "toggleAdvanced"
        case .openCode: "openCode"
        case .openInstall: "openInstall"
        case .back: "back"
        case .copyPrimaryCommand: "copyPrimaryCommand"
        case .done: "done"
        case .cancel: "cancel"
        }
    }

    func makeSpinner() -> StatusIndicatorView {
        let spinner = StatusIndicatorView.spinner()
        spinner.translatesAutoresizingMaskIntoConstraints = false
        let side = Typography.cardBody.pointSize
        NSLayoutConstraint.activate([
            spinner.widthAnchor.constraint(equalToConstant: side),
            spinner.heightAnchor.constraint(equalToConstant: side),
        ])
        spinner.spin(true)
        return spinner
    }

    func waitingRow(_ text: String, width: CGFloat) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = Metrics.space2
        row.translatesAutoresizingMaskIntoConstraints = false
        row.addArrangedSubview(makeSpinner())
        row.addArrangedSubview(makeLabel(text, font: Typography.cardBody, ink: .secondary, width: width - 24))
        return row
    }

    func makeLabel(_ text: String, font: NSFont, ink: ThemeInk, width: CGFloat?, header: Bool = false) -> ThemedLabel {
        let field = width == nil ? ThemedLabel(labelWithString: text) : ThemedLabel(wrappingLabelWithString: text)
        field.font = font
        field.themeColor = { addDeviceSheetInk(ink) }
        field.isSelectable = false
        if let width { field.preferredMaxLayoutWidth = width }
        if header { field.setAccessibilityRole(.staticText); field.setAccessibilityLabel(text) }
        return field
    }

    func makeDangerLabel(_ text: String, font: NSFont, width: CGFloat?) -> ThemedLabel {
        let field = width == nil ? ThemedLabel(labelWithString: text) : ThemedLabel(wrappingLabelWithString: text)
        field.font = font
        field.themeColor = { addDeviceDangerInk() }
        field.isSelectable = false
        if let width { field.preferredMaxLayoutWidth = width }
        return field
    }
}

/// A top-down document view for the computer list's scroll view.
private final class AddDeviceFlippedView: NSView {
    override var isFlipped: Bool { true }
}
