public import CmuxNextCompat
/// What one terminal view's link says about who sizes the grid: the "Sized for" notice behind the
/// dimensions chip, and the whole size state behind Connected Devices (the chip's popover and the
/// tab's Connected Devices…). Both are kept even before the link is connected (a restored tab or a
/// re-attach can get its size state before the replay connects it, and the daemon sends it again
/// only when it changes) and shown once it is; a disconnected or exited view no longer knows who
/// sets the grid, so it forgets both until the next link says again.
@MainActor
public final class TerminalLinkSizing {
    private var linkNotice: TerminalSizedFor?
    private var linkSharing: TerminalSizeSharing?
    /// Who shows the terminal and how its grid is sized; nil while the link is not connected.
    public private(set) var sharing: TerminalSizeSharing? {
        didSet {
            guard sharing != oldValue else { return }
            onSharingChange?(sharing)
            refreshConnectedDevices(error: nil)
        }
    }
    /// Connected Devices while open, and the settings it writes.
    var popover: TerminalConnectedDevicesPopover?
    var connectedSettings: (any TerminalSizingSettings)?
    /// Called when ``sharing`` changes (an open Connected Devices popover follows it).
    public var onSharingChange: (@MainActor (TerminalSizeSharing?) -> Void)?

    init() {}

    /// The link's status changed; returns the notice the chip shows now.
    func linkChanged(connected: Bool) -> TerminalSizedFor? {
        if !connected {
            linkNotice = nil
            linkSharing = nil
        }
        sharing = connected ? linkSharing : nil
        return connected ? linkNotice : nil
    }

    /// The link's notice; returns the notice the chip shows now.
    func noticed(_ notice: TerminalSizedFor?, connected: Bool) -> TerminalSizedFor? {
        linkNotice = notice
        return connected ? notice : nil
    }

    /// The link's size state.
    func shared(_ state: TerminalSizeSharing?, connected: Bool) {
        linkSharing = state
        sharing = connected ? state : nil
    }
}
