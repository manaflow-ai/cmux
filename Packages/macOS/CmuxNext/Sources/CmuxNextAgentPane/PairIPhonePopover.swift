public import AppKit
import CmuxNextDesign
import CoreImage

/// AppKit popover presenting a CoreImage-generated QR code and copyable pairing
/// link so the user can pair cmux iOS directly to this Mac's `AgentServerHost`
/// over LAN or Tailscale.
@MainActor
public final class PairIPhonePopover {
    private var popover: NSPopover?
    private let host: AgentServerHost

    public init(host: AgentServerHost = .shared) {
        self.host = host
    }

    /// Presents the Pair iPhone popover anchored to `positioningView`.
    public func show(relativeTo positioningView: NSView, preferredEdge: NSRectEdge = .maxY) {
        popover?.performClose(nil)
        let controller = PairIPhoneViewController(host: host)
        let pop = NSPopover()
        pop.contentViewController = controller
        pop.behavior = .transient
        pop.animates = true
        pop.contentSize = NSSize(width: 300, height: 392)
        pop.show(relativeTo: positioningView.bounds, of: positioningView, preferredEdge: preferredEdge)
        self.popover = pop
    }

    public func close() {
        popover?.performClose(nil)
        popover = nil
    }

    private static weak var activePresentedPopover: NSPopover?

    /// Convenience one-shot helper for toolbar buttons and settings actions.
    public static func present(relativeTo view: NSView, host: AgentServerHost = .shared) {
        activePresentedPopover?.performClose(nil)
        let controller = PairIPhoneViewController(host: host)
        let pop = NSPopover()
        pop.contentViewController = controller
        pop.behavior = .transient
        pop.animates = true
        pop.contentSize = NSSize(width: 300, height: 392)
        pop.show(relativeTo: view.bounds, of: view, preferredEdge: .maxY)
        activePresentedPopover = pop
    }
}

/// AppKit view controller rendering the QR code, LAN/Tailscale host address,
/// and Copy / Refresh controls with neutral cmux surface styling (no blue accents).
@MainActor
public final class PairIPhoneViewController: NSViewController {
    private let host: AgentServerHost
    private var loadTask: Task<Void, Never>?
    private var currentLink: AgentServerPairingLink?

    private let titleLabel = NSTextField(labelWithString: "Pair iPhone")
    private let subtitleLabel = NSTextField(wrappingLabelWithString: "Scan this code in the cmux iOS app over LAN or Tailscale.")
    private let qrContainer = NSView()
    private let qrImageView = NSImageView()
    private let spinner = NSProgressIndicator()
    private let hostLabel = NSTextField(labelWithString: "")
    private let urlField = NSTextField(labelWithString: "")
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let copyButton = NSButton(title: "Copy Link", target: nil, action: nil)
    private let refreshButton = NSButton(title: "Refresh", target: nil, action: nil)

    public init(host: AgentServerHost = .shared) {
        self.host = host
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    nonisolated deinit {
        guard Thread.isMainThread else { return }
        MainActor.assumeIsolated {
            loadTask?.cancel()
        }
    }

    override public func viewWillDisappear() {
        super.viewWillDisappear()
        loadTask?.cancel()
    }

    override public func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 392))
        root.wantsLayer = true
        self.view = root
        buildLayout(in: root)
    }

    override public func viewDidLoad() {
        super.viewDidLoad()
        mintNewCode()
    }

    private func buildLayout(in root: NSView) {
        titleLabel.font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        titleLabel.alignment = .center

        subtitleLabel.font = NSFont.systemFont(ofSize: 11.5)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.alignment = .center

        qrContainer.wantsLayer = true
        qrContainer.layer?.cornerRadius = 12
        qrContainer.layer?.backgroundColor = NSColor.white.cgColor
        qrContainer.layer?.borderWidth = 1
        qrContainer.layer?.borderColor = NSColor.separatorColor.cgColor
        qrContainer.translatesAutoresizingMaskIntoConstraints = false

        qrImageView.imageScaling = .scaleProportionallyUpOrDown
        qrImageView.translatesAutoresizingMaskIntoConstraints = false
        qrContainer.addSubview(qrImageView)

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.translatesAutoresizingMaskIntoConstraints = false
        qrContainer.addSubview(spinner)

        hostLabel.font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .medium)
        hostLabel.textColor = .labelColor
        hostLabel.alignment = .center
        hostLabel.lineBreakMode = .byTruncatingMiddle

        urlField.font = NSFont.monospacedSystemFont(ofSize: 10, weight: .regular)
        urlField.textColor = .secondaryLabelColor
        urlField.alignment = .center
        urlField.lineBreakMode = .byTruncatingMiddle
        urlField.maximumNumberOfLines = 1
        urlField.isSelectable = true

        statusLabel.font = NSFont.systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.alignment = .center

        copyButton.bezelStyle = .rounded
        copyButton.target = self
        copyButton.action = #selector(copyPairingLink)
        copyButton.isEnabled = false

        refreshButton.bezelStyle = .rounded
        refreshButton.target = self
        refreshButton.action = #selector(refreshPairingLink)

        let buttonRow = NSStackView(views: [copyButton, refreshButton])
        buttonRow.orientation = .horizontal
        buttonRow.spacing = 8
        buttonRow.distribution = .fillEqually

        let stack = NSStackView(views: [
            titleLabel,
            subtitleLabel,
            qrContainer,
            hostLabel,
            urlField,
            statusLabel,
            buttonRow,
        ])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor, constant: -16),

            subtitleLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            hostLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            urlField.widthAnchor.constraint(equalTo: stack.widthAnchor),
            statusLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            buttonRow.widthAnchor.constraint(equalTo: stack.widthAnchor),

            qrContainer.widthAnchor.constraint(equalToConstant: 204),
            qrContainer.heightAnchor.constraint(equalToConstant: 204),

            qrImageView.topAnchor.constraint(equalTo: qrContainer.topAnchor, constant: 12),
            qrImageView.leadingAnchor.constraint(equalTo: qrContainer.leadingAnchor, constant: 12),
            qrImageView.trailingAnchor.constraint(equalTo: qrContainer.trailingAnchor, constant: -12),
            qrImageView.bottomAnchor.constraint(equalTo: qrContainer.bottomAnchor, constant: -12),

            spinner.centerXAnchor.constraint(equalTo: qrContainer.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: qrContainer.centerYAnchor),
        ])
    }

    @objc private func refreshPairingLink() {
        mintNewCode()
    }

    @objc private func copyPairingLink() {
        guard let link = currentLink else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(link.deepLinkURL.absoluteString, forType: .string)
        statusLabel.stringValue = "Copied pairing link to clipboard."
    }

    private func mintNewCode() {
        loadTask?.cancel()
        currentLink = nil
        copyButton.isEnabled = false
        qrImageView.image = nil
        hostLabel.stringValue = "Starting agent server…"
        urlField.stringValue = ""
        statusLabel.stringValue = ""
        spinner.isHidden = false
        spinner.startAnimation(nil)

        loadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let link = try await self.host.mintPairingLink()
                try Task.checkCancellation()
                self.currentLink = link
                self.qrImageView.image = Self.makeQRCodeImage(for: link.deepLinkURL.absoluteString)
                self.hostLabel.stringValue = link.hostDisplay
                self.urlField.stringValue = link.deepLinkURL.absoluteString
                self.statusLabel.stringValue = "Ready to pair."
                self.copyButton.isEnabled = true
            } catch is CancellationError {
                return
            } catch {
                self.hostLabel.stringValue = "Pairing unavailable"
                self.urlField.stringValue = ""
                self.statusLabel.stringValue = error.localizedDescription
            }
            self.spinner.stopAnimation(nil)
            self.spinner.isHidden = true
        }
    }

    /// Generates a crisp black-on-white QR code `NSImage` using CoreImage's `CIQRCodeGenerator`.
    public static func makeQRCodeImage(for payload: String, scale: CGFloat = 8) -> NSImage? {
        guard let data = payload.data(using: .utf8),
              let filter = CIFilter(name: "CIQRCodeGenerator") else {
            return nil
        }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let context = CIContext(options: [.useSoftwareRenderer: false])
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: scaled.extent.width, height: scaled.extent.height))
    }
}
