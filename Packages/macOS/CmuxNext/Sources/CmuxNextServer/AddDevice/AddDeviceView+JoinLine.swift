public import AppKit
import CmuxNextCompat
import CmuxNextDesign
import Observation

/// The looks of the "Any machine: one line" way (preserved for API compatibility with existing shots).
public nonisolated enum JoinLineLayout: String, CaseIterable, Sendable {
    case card
    case steps
    case compact
}

/// Live join-line states rendered inside the Add a Device V2 hero section, plus text-field
/// delegation for the pairing-code input subview.
extension AddDeviceView: NSTextFieldDelegate {
    func buildJoinLine(in hero: NSStackView, width: CGFloat) {
        guard let join = model.joinLine else { return }
        switch join.phase {
        case .idle:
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
        case .minting:
            hero.addArrangedSubview(waitingRow(AddDeviceStrings.joinLineMinting, width: width))
        case let .showing(line):
            hero.addArrangedSubview(makeLabel(AddDeviceStrings.pairSignedOutDescription, font: Typography.cardBody,
                                              ink: .secondary, width: width))
            hero.addArrangedSubview(AddDeviceCommandWell(command: line.line, width: width,
                                                         accessibilityID: "cmux.addDevice.joinLine.line"))
            let status = NSStackView()
            status.orientation = .horizontal
            status.alignment = .centerY
            status.spacing = 7
            status.addArrangedSubview(makeSpinner())
            status.addArrangedSubview(JoinLineCountdownLabel(model: join))
            hero.addArrangedSubview(status)
            hero.addArrangedSubview(primaryFullWidthButton(
                .copyJoinLine,
                title: join.copied ? AddDeviceStrings.copiedLabel : AddDeviceStrings.copyCommand,
                id: "cmux.addDevice.button.copyJoinLine",
                width: width
            ))
        case let .joined(_, machine):
            hero.addArrangedSubview(AddDeviceStatusBanner(text: AddDeviceStrings.joinLineJoined(machine.name),
                                                          tone: .success, width: width))
            if join.checks.isEmpty {
                hero.addArrangedSubview(waitingRow(AddDeviceStrings.joinLineChecking, width: width))
            } else {
                let rows = join.checks.map { checkRow($0, width: width) }
                hero.addArrangedSubview(AddDeviceActionCard(rows: rows, width: width))
            }
            hero.addArrangedSubview(primaryFullWidthButton(
                .done,
                title: AddDeviceStrings.button(.done, copied: false),
                id: "cmux.addDevice.button.done",
                width: width
            ))
        case .expired:
            hero.addArrangedSubview(AddDeviceStatusBanner(text: AddDeviceStrings.joinLineExpired,
                                                          tone: .neutral, width: width))
            hero.addArrangedSubview(primaryFullWidthButton(
                .newJoinLine,
                title: AddDeviceStrings.button(.newJoinLine, copied: false),
                id: "cmux.addDevice.button.newJoinLine",
                width: width
            ))
        case let .failed(failure):
            hero.addArrangedSubview(AddDeviceStatusBanner(text: AddDeviceStrings.joinLineFailed(failure),
                                                          tone: .danger, width: width))
            let action: AddDeviceAction = failure == .signedOut ? .signIn : .newJoinLine
            hero.addArrangedSubview(primaryFullWidthButton(
                action,
                title: AddDeviceStrings.button(action, copied: false),
                id: "cmux.addDevice.button.\(Self.name(action))",
                width: width
            ))
        }
    }

    public func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSTextField else { return }
        if field === pairingCodeField {
            let formatted = model.updatePairingCode(field.stringValue)
            if field.stringValue != formatted {
                field.stringValue = formatted
                if let editor = field.currentEditor() {
                    editor.selectedRange = NSRange(location: (formatted as NSString).length, length: 0)
                }
            }
            pairingCodeContinueButton?.isEnabled = model.isPairingCodeComplete
        }
    }

    public func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard control === pairingCodeField else { return false }
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            submitPairingCodeFromView()
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            if model.perform(.cancel) { onClose() }
            return true
        default:
            return false
        }
    }

    private func checkRow(_ check: HostStepResult, width: CGFloat) -> NSView {
        let mark = ThemedLabel(labelWithString: Self.checkGlyph(check.state))
        mark.font = Typography.cardButton
        mark.isSelectable = false
        switch check.state {
        case .ok, .fixed: mark.themeColor = { addDeviceSuccessInk() }
        case .warn: mark.themeColor = { addDeviceAttentionInk() }
        case .fail: mark.themeColor = { addDeviceDangerInk() }
        case .skip: mark.themeColor = { addDeviceSheetInk(.tertiary) }
        }

        let row = NSStackView()
        row.orientation = .horizontal
        row.spacing = Metrics.space2
        row.alignment = .firstBaseline
        row.edgeInsets = NSEdgeInsets(top: 7, left: 12, bottom: 7, right: 12)
        row.translatesAutoresizingMaskIntoConstraints = false
        row.addArrangedSubview(mark)

        let text = [AddMachineStrings.step(check.step), check.state == .fail ? check.fix ?? check.detail : check.detail]
            .filter { !$0.isEmpty }.joined(separator: ": ")
        row.addArrangedSubview(makeLabel(text, font: Typography.cardCaption, ink: .secondary, width: width - 44))
        row.widthAnchor.constraint(equalToConstant: width).isActive = true
        return row
    }

    private static func checkGlyph(_ state: HostStepState) -> String {
        switch state {
        case .ok, .fixed: "✓"
        case .warn: "!"
        case .fail: "✕"
        case .skip: "–"
        }
    }
}

/// "Waiting · expires in 9:41", redrawn on each countdown tick, in the attention color under a minute.
@MainActor
final class JoinLineCountdownLabel: NSTextField {
    private struct ColorKey: Equatable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        init(_ color: NSColor) {
            let resolved = color.usingColorSpace(.sRGB) ?? color
            red = resolved.redComponent
            green = resolved.greenComponent
            blue = resolved.blueComponent
            alpha = resolved.alphaComponent
        }
    }

    private struct AppliedColorKey: Equatable {
        let isUrgent: Bool
        let color: ColorKey
    }

    private let model: MachineJoinLineModel
    private var appliedColorKey: AppliedColorKey?
    var onApplyColor: (@MainActor () -> Void)?

    init(model: MachineJoinLineModel) {
        self.model = model
        super.init(frame: .zero)
        isEditable = false
        isSelectable = false
        isBordered = false
        drawsBackground = false
        font = Typography.cardMonospaced(TypeScale.Base.caption)
        setAccessibilityIdentifier("cmux.addDevice.joinLine.countdown")
        draw()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColor(secondsLeft: model.secondsLeft ?? 0)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColor(secondsLeft: model.secondsLeft ?? 0)
    }

    /// Draws the time left and draws again when it changes. The chain ends with the label: a
    /// change after it left the window finds `self` gone.
    private func draw() {
        drawTracking = CancellableTracking.track {
            let left = model.secondsLeft ?? 0
            let nextText = AddDeviceStrings.waitingExpires(left)
            if stringValue != nextText { stringValue = nextText }
            applyColor(secondsLeft: left)
        } onChange: { [weak self] in
            Task { @MainActor in self?.draw() }
        }.registration.held
    }

    func applyColor(secondsLeft: Int) {
        let urgent = secondsLeft < 60
        performWithTheme {
            let color = urgent ? Palette.attention : Palette.sheetText(.secondary)
            let key = AppliedColorKey(isUrgent: urgent, color: ColorKey(color))
            guard appliedColorKey != key else { return }
            appliedColorKey = key
            textColor = color
            onApplyColor?()
        }
    }

    /// The armed tracking of ``draw()``: one at a time, cancelled when the label is released.
    private var drawTracking: CancellableTracking.Held?
}
