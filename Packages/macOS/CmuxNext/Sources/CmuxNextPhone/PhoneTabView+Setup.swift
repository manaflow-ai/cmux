import AppKit

/// The phone tab's quiet way into Set Up iPhone Use: while a real iPhone is shown and none of its drivers is ready,
/// one small glass row over the bottom of the screen says so with a link to the guide and a Dismiss (per phone,
/// for this run of the app). It is never a sheet and never opens by itself. With a driver ready, the status line
/// names the one in use instead ("Driven by Developer").
@MainActor
final class PhoneSetupLink {
    let label = NSTextField(labelWithString: IPhoneSetupStrings.tabNeedsSetup)
    let link = NSButton()
    let close = NSButton()
    private(set) lazy var view: NSView = {
        let row = NSStackView(views: [label, link, close])
        row.orientation = .horizontal
        row.spacing = 6
        row.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 6)
        let glass = PhoneTabChrome.glass(row, height: 28)
        glass.setAccessibilityIdentifier("phone.setupLink")
        return glass
    }()

    init() {
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        link.title = IPhoneSetupStrings.tabLink
        link.isBordered = false
        link.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
        link.contentTintColor = .controlAccentColor
        link.setAccessibilityIdentifier("phone.setupLink.open")
        close.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: IPhoneSetupStrings.dismiss)
        close.isBordered = false
        close.imageScaling = .scaleProportionallyDown
        close.contentTintColor = .tertiaryLabelColor
        close.toolTip = IPhoneSetupStrings.dismiss
        close.setAccessibilityIdentifier("phone.setupLink.dismiss")
        close.widthAnchor.constraint(equalToConstant: 18).isActive = true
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
        setupLink.link.target = self
        setupLink.link.action = #selector(openSetupGuide)
        setupLink.close.target = self
        setupLink.close.action = #selector(dismissSetupLink)
        row.isHidden = true
    }

    /// Shows or hides the link for the phone shown now, from its drivers' last readiness.
    func syncSetupLink() {
        guard let device = selected, device.mode == .device else {
            setupLink.view.isHidden = true
            return
        }
        let readiness = service.drivers.lastReadiness(device.id.raw)
        let offered = IPhoneSetupGuide.offers(phone: device, readiness: readiness)
            && !service.setupLinkDismissed.contains(device.id) && service.openSetupGuide != nil
        setupLink.view.isHidden = !offered
    }

    /// The status line's quiet driver note for a real iPhone with a driver in use (empty otherwise).
    var driverHint: String {
        guard let device = selected, device.mode == .device,
              let kind = service.drivers.activeDriver(device.id.raw),
              let way = IPhoneSetupGuide.Way(rawValue: kind.rawValue) else { return "" }
        return IPhoneSetupStrings.tabDriver(IPhoneSetupStrings.name(way))
    }

    @objc func openSetupGuide() {
        service.openSetupGuide?(deviceID)
    }

    @objc func dismissSetupLink() {
        guard let id = deviceID else { return }
        service.setupLinkDismissed.insert(id)
        syncSetupLink()
    }
}
