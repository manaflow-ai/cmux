public import AppKit
import CmuxNextDesign

/// An agent driving a browser tab (it holds the tab's automation lease, RFD 0125 D7.5), as the pane shows it.
/// Nil on the tab state is no agent, or the marks turned off (`browser.agents.driveIndicator`).
public struct BrowserAgentDrive: Equatable {
    /// Which marks show: the three gallery variants of D7.5, by `browser.agents.driveIndicator`'s values (its
    /// `off` is no case: no marks). Stop shows in each.
    public enum Marks: String, Equatable, Sendable, CaseIterable {
        /// D7.5 as written: the D1 ring on the profile button, the 2 pt pane border and Stop.
        case ringBorderStop
        /// The pane border and Stop; the profile button stays plain.
        case borderStop
        /// The profile button's ring and Stop; no pane border.
        case ringStop

        var showsRing: Bool { self != .borderStop }
        var showsBorder: Bool { self != .ringStop }
    }

    /// The lease holder's session (what Stop revokes).
    public var session: String
    /// The agent's name, for Stop's tooltip.
    public var label: String
    /// The agent's color: the ring and the border.
    public var color: NSColor
    public var marks: Marks

    public init(session: String, label: String, color: NSColor, marks: Marks) {
        self.session = session
        self.label = label
        self.color = color
        self.marks = marks
    }
}

/// The Stop control over the page's top trailing corner: it floats on the overlay host
/// (`PageFloatingOverlays`), so it shows above Chromium pages too.
final class BrowserAgentStopButton: ChromeTextButton {
    /// The session Stop ends.
    var session = ""
    var onStop: ((String) -> Void)?

    init() {
        super.init(title: Strings.agentDriveStop, prominent: true, action: nil, target: nil)
        action = #selector(stop)
        target = self
        setAccessibilityIdentifier("browser.agentDrive.stop")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @objc private func stop() { onStop?(session) }
}

extension BrowserChromeView {
    /// The page's outline: the agent's border in its color wins over focus mode's gray one.
    func updatePageBorder() {
        let agentBorder = agentDrive?.marks.showsBorder ?? false
        contentContainer.layer?.borderWidth = Metrics.lineWidth(agentBorder || showsFocusModeIndicator ? 2 : 0)
        updateColors()
    }

    /// The agent's border color while it shows, else nil (the separator gray).
    var agentBorderColor: CGColor? {
        guard let drive = agentDrive, drive.marks.showsBorder else { return nil }
        return drive.color.cgColor
    }

    func applyAgentDrive() {
        updatePageBorder()
        toolbarButtons.agentRingColor = agentDrive.flatMap { $0.marks.showsRing ? $0.color : nil }
        if let drive = agentDrive {
            let stop = agentStopButton ?? makeAgentStopButton()
            stop.session = drive.session
            stop.onStop = { [weak self] session in self?.onAgentStop?(session) }
            stop.toolTip = Strings.agentDriveStopHelp(drive.label)
            stop.setAccessibilityHelp(stop.toolTip)
        } else if let stop = agentStopButton {
            pageOverlays.remove(stop)
        }
        syncPageOverlays()
    }

    /// The Stop control shown now (tests, diagnostics).
    var agentStopButton: BrowserAgentStopButton? {
        pageOverlays.views.lazy.compactMap { $0 as? BrowserAgentStopButton }.first
    }

    private func makeAgentStopButton() -> BrowserAgentStopButton {
        let stop = BrowserAgentStopButton()
        // A far x pins it to the top trailing corner: an anchored x is clamped inside the page.
        pageOverlays.add(stop, placement: .anchored(topLeft: CGPoint(x: 100_000, y: BrowserMetrics.overlayInset)))
        return stop
    }
}
