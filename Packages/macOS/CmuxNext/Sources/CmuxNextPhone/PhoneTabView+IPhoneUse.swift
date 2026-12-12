import AppKit
import CmuxNextCompat

/// iPhone Use in the phone tab: while an agent drives the phone shown, a banner over the screen says so with a
/// Stop button (agents take no further action on this phone until the person allows it again), and each agent
/// touch draws a ripple where it landed.
@MainActor
final class PhoneAgentBanner {
    let label = NSTextField(labelWithString: "")
    let button = NSButton()
    let icon = NSImageView()
    private(set) lazy var view: NSView = {
        let row = NSStackView(views: [icon, label, button])
        row.orientation = .horizontal
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 6)
        let glass = PhoneTabChrome.glass(row, height: 30)
        glass.setAccessibilityIdentifier("phone.iphoneUse.banner")
        return glass
    }()

    init() {
        icon.image = NSImage(systemSymbolName: "iphone.radiowaves.left.and.right", accessibilityDescription: nil)
        icon.contentTintColor = .controlAccentColor
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.lineBreakMode = .byTruncatingTail
        label.usesSingleLineMode = true
        // Just under the banner's width cap: the text truncates when the tab is narrow, but never shrinks to
        // nothing (at .defaultLow the stack view collapsed it and the banner showed only its icon and button).
        label.setContentCompressionResistancePriority(.defaultHigh - 1, for: .horizontal)
        label.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        button.bezelStyle = .push
        button.controlSize = .small
        button.setAccessibilityIdentifier("phone.iphoneUse.stop")
    }

    /// What the banner says: an agent drives the phone (Stop), the person stopped agents (Allow Again), or nothing.
    enum Shown: Equatable {
        case hidden
        case driving(agent: String?)
        case stopped
    }

    func show(_ shown: Shown) {
        switch shown {
        case .hidden: view.isHidden = true
        case .driving(let agent):
            view.isHidden = false
            label.stringValue = PhoneStrings.agentUsing(agent)
            button.title = PhoneStrings.stopAgent
            icon.contentTintColor = .controlAccentColor
        case .stopped:
            view.isHidden = false
            label.stringValue = PhoneStrings.agentsStopped
            button.title = PhoneStrings.allowAgain
            icon.contentTintColor = .secondaryLabelColor
        }
    }
}

extension PhoneTabView {
    /// The banner's state for the phone shown now.
    var agentBannerState: PhoneAgentBanner.Shown {
        guard let id = deviceID else { return .hidden }
        let use = service.iPhoneUse
        if use.stopped.contains(id) { return .stopped }
        if let activity = use.activity[id] { return .driving(agent: activity.agent.name) }
        return .hidden
    }

    func buildAgentBanner() {
        let banner = agentBanner.view
        banner.translatesAutoresizingMaskIntoConstraints = false
        addSubview(banner)
        NSLayoutConstraint.activate([
            banner.topAnchor.constraint(equalTo: screen.topAnchor, constant: 8),
            banner.centerXAnchor.constraint(equalTo: centerXAnchor),
            banner.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -48),
        ])
        agentBanner.button.target = self
        agentBanner.button.action = #selector(agentBannerPressed)
        agentBanner.show(.hidden)
    }

    /// Follows the phone's agent activity: the banner, and a ripple per agent touch.
    func followIPhoneUse() -> Task<Void, Never> {
        Task { [weak self] in
            guard let use = self?.service.iPhoneUse else { return }
            var lastTouches: [PhoneDeviceID: Int] = [:]
            for await _ in ObservationStream({ (use.activity, use.stopped) }) {
                guard let self else { return }
                agentBanner.show(agentBannerState)
                guard let id = deviceID, let activity = use.activity[id] else { continue }
                defer { lastTouches[id] = activity.touchCount }
                guard activity.touchCount != lastTouches[id, default: 0], let touch = activity.lastTouch else { continue }
                guard let size = try? await service.backend.screenPoints(id), size.x > 0, size.y > 0 else { continue }
                screen.ripple(at: CGPoint(x: touch.x / size.x, y: touch.y / size.y))
            }
        }
    }

    @objc func agentBannerPressed() {
        guard let id = deviceID else { return }
        if service.iPhoneUse.stopped.contains(id) {
            service.iPhoneUse.resume(id)
        } else {
            service.iPhoneUse.stop(id)
        }
    }
}
