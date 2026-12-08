public import AppKit
import CmuxNextDesign
import Observation

/// The Add a Device V2 sheet content (AppKit, Settings Phase 1 neutral sheet):
/// zero tabs; the root view leads directly with the primary pairing action above a clean
/// "Other ways" grouped card that pushes into minimalist subviews or hands off to Add Machine.
@MainActor
public final class AddDeviceView: NSView {
    public let model: AddDeviceModel
    /// The card should close (a hand-off to Add Machine or Add Server, Done or Cancel).
    public var onClose: () -> Void = {}
    /// The fitting size changed (another screen, platform, or host list loaded).
    public var onResize: (NSSize) -> Void = { _ in }
    /// The displayed screen changed (so the panel can focus the pairing-code input on arrival).
    var onScreenChange: () -> Void = {}

    static let width: CGFloat = 420
    static let listMaxHeight: CGFloat = 220

    private static let horizontalPadding: CGFloat = 18
    private static var primaryButtonHeight: CGFloat { 34 * Typography.userScale }
    private static var footerButtonHeight: CGFloat { 30 * Typography.userScale }
    private static var codeFieldHeight: CGFloat { 38 * Typography.userScale }

    let stack = NSStackView()
    /// The "Any machine: one line" way's look (preserved for API compatibility with existing shots).
    public let joinLineLayout: JoinLineLayout
    private var actions: [AddDeviceAction] = []
    private var lastScreen: AddDeviceModel.Screen?
    weak var pairingCodeField: ThemedTextField?
    weak var pairingCodeContinueButton: CmuxDialogButtonView?

    public init(model: AddDeviceModel, joinLineLayout: JoinLineLayout = .card) {
        self.model = model
        self.joinLineLayout = joinLineLayout
        super.init(frame: NSRect(x: 0, y: 0, width: Self.width, height: 200))
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityIdentifier("cmux.addDevice")
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.width),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        render()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Gives the keyboard to the pairing-code input when that subview is shown.
    func focusInitialIfNeeded() {
        guard model.screen == .enterCode, let field = pairingCodeField, let window else { return }
        FocusRoute(.person, "Add a Device opened pairing code input").moveKeyboard(in: window, to: field)
    }

    /// Runs the primary Return shortcut for the current screen. Returns true when handled.
    @discardableResult
    func performPrimaryAction() -> Bool {
        switch model.screen {
        case .home:
            if model.offersInvite {
                return runAction(.pairAnotherMachine)
            }
            if let join = model.joinLine, join.phase != .idle {
                switch join.phase {
                case .showing: return runAction(.copyJoinLine)
                case .joined: return runAction(.done)
                case .failed(.signedOut): return runAction(.signIn)
                case .expired, .failed: return runAction(.newJoinLine)
                case .idle, .minting: return false
                }
            }
            return runAction(.copyPrimaryCommand)
        case .enterCode:
            submitPairingCodeFromView()
            return true
        case .installNewDevice:
            return runAction(model.platform.setupLine == nil ? .done : .copyLine)
        case .network:
            return runAction(.otherComputer)
        }
    }

    /// Draws the model and re-draws when an observed property read here changes.
    private func render() {
        let previousScreen = lastScreen
        let hadCodeFocus = pairingCodeField?.currentEditor() != nil
            || (pairingCodeField != nil && window?.firstResponder === pairingCodeField)
        withObservationTracking { build() } onChange: { [weak self] in
            Task { @MainActor in self?.render() }
        }
        let screenChanged = previousScreen != model.screen
        lastScreen = model.screen
        layoutSubtreeIfNeeded()
        onResize(fittingSize)
        if screenChanged {
            onScreenChange()
        } else if hadCodeFocus, model.screen == .enterCode, let field = pairingCodeField, let window {
            FocusRoute(.person, "keep focus in Add a Device pairing code field").moveKeyboard(in: window, to: field)
            if let editor = field.currentEditor() {
                editor.selectedRange = NSRange(location: (field.stringValue as NSString).length, length: 0)
            }
        }
    }

    private func build() {
        actions.removeAll()
        pairingCodeField = nil
        pairingCodeContinueButton = nil
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }

        let contentWidth = Self.width - Self.horizontalPadding * 2
        stack.addArrangedSubview(buildHeader())
        let headerDivider = AddDeviceHairline()
        stack.addArrangedSubview(headerDivider)
        headerDivider.widthAnchor.constraint(equalToConstant: Self.width).isActive = true

        switch model.screen {
        case .home:
            stack.addArrangedSubview(buildBody(contentWidth: contentWidth) { body in
                buildHome(in: body, width: contentWidth)
            })
        case .enterCode:
            stack.addArrangedSubview(buildBody(contentWidth: contentWidth) { body in
                buildEnterCode(in: body, width: contentWidth)
            })
            stack.addArrangedSubview(buildFooter(
                leading: [footerButton(.back, title: AddDeviceStrings.back, role: .normal, id: "cmux.addDevice.button.back")],
                trailing: [makeContinueCodeButton()]
            ))
        case .installNewDevice:
            stack.addArrangedSubview(buildBody(contentWidth: contentWidth) { body in
                buildInstallNewDevice(in: body, width: contentWidth)
            })
            let trailingAction: AddDeviceAction = model.platform.setupLine == nil ? .done : .copyLine
            let trailingTitle = model.platform.setupLine == nil
                ? AddDeviceStrings.button(.done, copied: false)
                : (model.copied ? AddDeviceStrings.copiedLabel : AddDeviceStrings.copyCommand)
            stack.addArrangedSubview(buildFooter(
                leading: [footerButton(.back, title: AddDeviceStrings.back, role: .normal, id: "cmux.addDevice.button.back")],
                trailing: [footerButton(trailingAction, title: trailingTitle, role: .default,
                                        id: "cmux.addDevice.button.\(Self.name(trailingAction))")]
            ))
        case .network:
            stack.addArrangedSubview(buildBody(contentWidth: contentWidth) { body in
                buildNetwork(in: body, width: contentWidth)
            })
            stack.addArrangedSubview(buildFooter(
                leading: [footerButton(.back, title: AddDeviceStrings.back, role: .normal, id: "cmux.addDevice.button.back")],
                trailing: [footerButton(.otherComputer, title: AddDeviceStrings.enterHost, role: .default,
                                        id: "cmux.addDevice.button.otherComputer")]
            ))
        }
    }

    // MARK: Header & Chrome

    private var headerTitle: String {
        switch model.screen {
        case .home: AddDeviceStrings.title
        case .enterCode: AddDeviceStrings.codeTitle
        case .installNewDevice: AddDeviceStrings.installTitle
        case .network: AddDeviceStrings.sshTitle
        }
    }

    private func buildHeader() -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 14, left: model.screen == .home ? Self.horizontalPadding : 12,
                                      bottom: 12, right: 14)
        row.translatesAutoresizingMaskIntoConstraints = false

        if model.screen != .home {
            let back = AddDeviceIconButton(symbol: "chevron.left", accessibilityLabel: AddDeviceStrings.back,
                                           accessibilityID: "cmux.addDevice.header.back", side: 26,
                                           target: self, action: #selector(backPressed(_:)))
            row.addArrangedSubview(back)
            row.setCustomSpacing(6, after: back)
        }

        let title = makeLabel(headerTitle, font: Typography.dialogTitle, ink: .primary, width: nil, header: true)
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        row.addArrangedSubview(title)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        row.addArrangedSubview(spacer)

        let close = AddDeviceIconButton(symbol: "xmark", accessibilityLabel: AddDeviceStrings.close,
                                        accessibilityID: "cmux.addDevice.header.close", side: 28,
                                        target: self, action: #selector(closePressed(_:)))
        row.addArrangedSubview(close)
        row.widthAnchor.constraint(equalToConstant: Self.width).isActive = true
        return row
    }

    private func buildBody(contentWidth: CGFloat, populate: (NSStackView) -> Void) -> NSView {
        let body = NSStackView()
        body.orientation = .vertical
        body.alignment = .leading
        body.spacing = 13
        body.edgeInsets = NSEdgeInsets(top: 16, left: Self.horizontalPadding, bottom: 16, right: Self.horizontalPadding)
        body.translatesAutoresizingMaskIntoConstraints = false
        populate(body)
        body.widthAnchor.constraint(equalToConstant: Self.width).isActive = true
        return body
    }

    private func buildFooter(leading: [NSView], trailing: [NSView]) -> NSView {
        let container = NSStackView()
        container.orientation = .vertical
        container.alignment = .leading
        container.spacing = 0
        container.translatesAutoresizingMaskIntoConstraints = false

        let divider = AddDeviceHairline()
        container.addArrangedSubview(divider)
        divider.widthAnchor.constraint(equalToConstant: Self.width).isActive = true

        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = Metrics.space2
        row.edgeInsets = NSEdgeInsets(top: 12, left: Self.horizontalPadding, bottom: 14, right: Self.horizontalPadding)
        row.translatesAutoresizingMaskIntoConstraints = false
        for view in leading { row.addArrangedSubview(view) }
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        row.addArrangedSubview(spacer)
        for view in trailing { row.addArrangedSubview(view) }
        row.widthAnchor.constraint(equalToConstant: Self.width).isActive = true
        container.addArrangedSubview(row)
        return container
    }

    // MARK: Home Screen (Zero Tabs)

    private func buildHome(in body: NSStackView, width: CGFloat) {
        let hero = NSStackView()
        hero.orientation = .vertical
        hero.alignment = .leading
        hero.spacing = 10
        hero.translatesAutoresizingMaskIntoConstraints = false

        let heading = makeLabel(AddDeviceStrings.pairHeading, font: Typography.cardTitle, ink: .primary, width: width)
        hero.addArrangedSubview(heading)

        if model.offersInvite {
            hero.setCustomSpacing(3, after: heading)
            hero.addArrangedSubview(makeLabel(AddDeviceStrings.pairDescription, font: Typography.cardBody,
                                              ink: .secondary, width: width))
            hero.addArrangedSubview(primaryFullWidthButton(
                .pairAnotherMachine,
                title: AddDeviceStrings.button(.pairAnotherMachine, copied: false),
                id: "cmux.addDevice.button.pairAnotherMachine",
                width: width
            ))
        } else if let join = model.joinLine, join.phase != .idle {
            buildJoinLine(in: hero, width: width)
        } else {
            hero.setCustomSpacing(3, after: heading)
            hero.addArrangedSubview(makeLabel(AddDeviceStrings.pairSignedOutDescription, font: Typography.cardBody,
                                              ink: .secondary, width: width))
            if let command = AddDevicePlatform.macOrLinux.setupLine {
                hero.addArrangedSubview(AddDeviceCommandWell(command: command, width: width,
                                                             accessibilityID: "cmux.addDevice.setupLine"))
            }
            hero.addArrangedSubview(primaryFullWidthButton(
                .copyPrimaryCommand,
                title: model.copied ? AddDeviceStrings.copiedLabel : AddDeviceStrings.copyCommand,
                id: "cmux.addDevice.button.copyLine",
                width: width
            ))
        }
        hero.widthAnchor.constraint(equalToConstant: width).isActive = true
        body.addArrangedSubview(hero)
        body.setCustomSpacing(14, after: hero)

        let kicker = makeLabel(AddDeviceStrings.otherWays, font: Typography.cardCaption, ink: .tertiary, width: width)
        body.addArrangedSubview(kicker)
        body.setCustomSpacing(6, after: kicker)

        let rows: [NSView] = [
            actionRow(title: AddDeviceStrings.rowEnterCode, action: .openCode, id: "cmux.addDevice.row.enterCode"),
            actionRow(title: AddDeviceStrings.rowInstallNewDevice, action: .openInstall, id: "cmux.addDevice.row.installNewDevice"),
            actionRow(title: AddDeviceStrings.rowConnectSSH, action: .otherComputer, id: "cmux.addDevice.row.connectSSH"),
        ]
        body.addArrangedSubview(AddDeviceActionCard(rows: rows, width: width))
    }

    // MARK: Enter Pairing Code Subview

    private func buildEnterCode(in body: NSStackView, width: CGFloat) {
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

    private func makeContinueCodeButton() -> CmuxDialogButtonView {
        let spec = CmuxDialogButton(id: "enterCode", title: AddDeviceStrings.codeContinue, role: .default)
        let view = CmuxDialogButtonView(spec, hint: nil, keycap: false, target: self, action: #selector(continueCodePressed(_:)))
        view.setButtonHeight(Self.footerButtonHeight)
        view.isEnabled = model.isPairingCodeComplete
        view.setAccessibilityIdentifier("cmux.addDevice.button.enterCode")
        pairingCodeContinueButton = view
        return view
    }

    // MARK: Install on a New Device Subview

    private func buildInstallNewDevice(in body: NSStackView, width: CGFloat) {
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
    }

    // MARK: Network / SSH Subview (when opened explicitly via way: .network)

    private func buildNetwork(in body: NSStackView, width: CGFloat) {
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
        let document = FlippedView()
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

    // MARK: Controls & Helpers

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

    func primaryFullWidthButton(_ action: AddDeviceAction, title: String, id: String, width: CGFloat) -> CmuxDialogButtonView {
        let spec = CmuxDialogButton(id: Self.name(action), title: title, role: .default)
        let view = CmuxDialogButtonView(spec, hint: nil, keycap: false, target: self, action: #selector(pressed(_:)))
        view.setButtonHeight(Self.primaryButtonHeight)
        view.tag = actions.count
        actions.append(action)
        view.setAccessibilityIdentifier(id)
        view.widthAnchor.constraint(equalToConstant: width).isActive = true
        return view
    }

    func footerButton(_ action: AddDeviceAction, title: String, role: CmuxDialogButton.Role, id: String) -> CmuxDialogButtonView {
        let spec = CmuxDialogButton(id: Self.name(action), title: title, role: role)
        let view = CmuxDialogButtonView(spec, hint: nil, keycap: false, target: self, action: #selector(pressed(_:)))
        view.setButtonHeight(Self.footerButtonHeight)
        view.tag = actions.count
        actions.append(action)
        view.setAccessibilityIdentifier(id)
        return view
    }

    private func actionRow(title: String, action: AddDeviceAction, id: String) -> AddDeviceActionRow {
        let row = AddDeviceActionRow(title: title, accessibilityID: id, target: self, action: #selector(pressed(_:)))
        row.tag = actions.count
        actions.append(action)
        return row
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

    @discardableResult
    private func runAction(_ action: AddDeviceAction) -> Bool {
        if model.perform(action) { onClose() }
        return true
    }

    func submitPairingCodeFromView() {
        if model.submitPairingCode() { onClose() }
    }

    @objc private func pressed(_ sender: NSButton) {
        guard actions.indices.contains(sender.tag) else { return }
        _ = runAction(actions[sender.tag])
    }

    @objc private func continueCodePressed(_ sender: NSButton) {
        submitPairingCodeFromView()
    }

    @objc private func backPressed(_ sender: NSButton) {
        _ = model.perform(.back)
    }

    @objc private func closePressed(_ sender: NSButton) {
        if model.perform(.cancel) { onClose() }
    }
}

/// A top-down document view for the computer list's scroll view.
private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
