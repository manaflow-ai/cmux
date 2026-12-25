import AppKit
import CmuxNextDesign

/// The footer's Cloud v1 button: a paid cmux Classic account's way to its machines. The App says when it is there
/// and what a press opens.
@MainActor
public final class SidebarCloudButton {
    let button = SidebarIconButton(symbol: "cloud", pointSize: { Metrics.iconSize }, label: Strings.cloudV1)
    private weak var host: SidebarView?
    /// A press: the App shows or hides the Cloud v1 pane in the right dock.
    public var onPress: (() -> Void)?
    /// Whether the account has a paid Classic plan; without one the button takes no room.
    public var isAvailable = false { didSet { if oldValue != isAvailable { host?.needsLayout = true } } }

    init(host: SidebarView) {
        self.host = host
        button.setAccessibilityIdentifier("cmux.sidebar.cloudV1")
        button.isHidden = true
        button.onPress = { [weak self] in self?.onPress?() }
    }

    /// Adds the footer line's buttons after the profile avatar: Cloud v1, then Live.
    func installFooter() {
        guard let host else { return }
        host.addSubview(button)
        host.liveButton.setAccessibilityIdentifier("cmux.sidebar.live")
        host.liveButton.showsLabelToolTip = false
        host.liveButton.onPress = { [weak host] in host?.onLiveToggle?() }
        host.liveButton.menuProvider = { [weak host] in host?.liveMenu() }
        host.addSubview(host.liveButton)
    }
}

extension Strings {
    static var cloudV1: String { String(localized: "sidebar.cloudV1", defaultValue: "Cloud v1", bundle: .localizedModule) }
}
