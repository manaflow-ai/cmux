import AppKit

/// The phone tab's iPhone Use status: while a real iPhone is shown and isn't ready over Bluetooth, one small glass
/// row over the bottom of the screen says the single next step ("Allow cmux to use Bluetooth." with its button,
/// "On your iPhone, open Settings > Bluetooth…"), All Steps… (Settings > iPhone Use, where the whole checklist shows)
/// and Dismiss (per phone, for this run of the app). Never a sheet, never a window.
@MainActor
final class PhoneSetupLink {
    let label = NSTextField(labelWithString: "")
    let button = NSButton()
    let steps = NSButton()
    let close = NSButton()
    private(set) lazy var view: NSView = {
        let row = NSStackView(views: [label, button, steps, close])
        row.orientation = .horizontal
        row.spacing = 6
        row.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 6)
        let glass = PhoneTabChrome.glass(row, height: 28)
        glass.setAccessibilityIdentifier("phone.bluetoothStatus")
        return glass
    }()

    init() {
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setAccessibilityIdentifier("phone.bluetoothStatus.line")
        button.title = IPhoneBluetoothStatusStrings.allowBluetooth
        button.isBordered = false
        button.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
        button.contentTintColor = .controlAccentColor
        button.setAccessibilityIdentifier("phone.bluetoothStatus.allow")
        steps.title = IPhoneBluetoothStatusStrings.showSteps
        steps.isBordered = false
        steps.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        steps.contentTintColor = .controlAccentColor
        steps.setAccessibilityIdentifier("phone.bluetoothStatus.steps")
        close.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: IPhoneBluetoothStatusStrings.dismiss)
        close.isBordered = false
        close.imageScaling = .scaleProportionallyDown
        close.contentTintColor = .tertiaryLabelColor
        close.toolTip = IPhoneBluetoothStatusStrings.dismiss
        close.setAccessibilityIdentifier("phone.bluetoothStatus.dismiss")
        close.widthAnchor.constraint(equalToConstant: 18).isActive = true
    }

    /// Shows `status`'s line ("Checking Bluetooth permission…" while Allow Bluetooth's answer is read), with Allow
    /// Bluetooth only when that is the step.
    func show(_ status: IPhoneBluetoothStatus) {
        label.stringValue = status.line
        button.isHidden = !status.offersAllowBluetooth
    }
}

extension PhoneTabView {
    func buildSetupLink() {
        let row = setupLink.view
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.bottomAnchor.constraint(equalTo: screen.bottomAnchor, constant: -10),
            row.centerXAnchor.constraint(equalTo: centerXAnchor),
            row.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -48),
        ])
        setupLink.button.target = self
        setupLink.button.action = #selector(allowBluetooth)
        setupLink.steps.target = self
        setupLink.steps.action = #selector(showSetupSteps)
        setupLink.close.target = self
        setupLink.close.action = #selector(dismissSetupLink)
        row.isHidden = true
    }

    /// Shows or hides the step for the phone shown now, from the last status read (and asks for a fresh one).
    func syncSetupLink() {
        guard let device = selected, device.mode == .device else {
            setupLink.view.isHidden = true
            return
        }
        service.refreshBluetoothStatus()
        guard let status = service.bluetoothStatus, status.phone == device.id, !status.isReady, status.next != .checking,
              !service.statusLineDismissed.contains(device.id) else {
            setupLink.view.isHidden = true
            return
        }
        setupLink.show(status)
        setupLink.view.isHidden = false
    }

    @objc func allowBluetooth() {
        service.allowBluetooth?()
    }

    @objc func showSetupSteps() {
        service.openIPhoneUseSettings?()
    }

    @objc func dismissSetupLink() {
        guard let id = deviceID else { return }
        service.statusLineDismissed.insert(id)
        syncSetupLink()
    }
}
