import CoreGraphics

/// Which of the phone tab's dock controls fit a pane. A narrow pane keeps the most needed and drops the rest
/// whole, so nothing draws over its neighbour (a 195 pt pane drew Send over the red stop button, 2026-12-09).
enum PhoneDockFit {
    static let icon: CGFloat = 32
    static let spacing: CGFloat = 2
    static let inset: CGFloat = 8
    /// Room around the dock inside the pane.
    static let margin: CGFloat = 24
    static let divider: CGFloat = 1
    /// The dock capsule's height: an icon with 4 pt above and below.
    static let height: CGFloat = icon + 8
    static let notesWidth: CGFloat = 180

    enum Control: Hashable, CaseIterable {
        case home, switcher, lock, screenshot, record, notes, send

        var isHardware: Bool { self == .home || self == .switcher || self == .lock }
        var width: CGFloat { self == .notes ? PhoneDockFit.notesWidth : PhoneDockFit.icon }
    }

    /// What to show of `wanted` in `width` points, in dock order, and whether the divider shows: only
    /// between a hardware button and a capture button, never at an end. Dropped first: the notes, Send,
    /// then Record and Screenshot, then Lock, App Switcher and Home; while `recording`, Stop goes last of all,
    /// so a recording can always be stopped.
    static func fit(_ wanted: Set<Control>, width: CGFloat, recording: Bool) -> (shown: [Control], divider: Bool) {
        // While recording, Stop comes before everything, so the narrowest dock can still end the recording.
        let order: [Control] = recording ? [.record, .home, .switcher, .lock, .screenshot, .send, .notes]
            : [.home, .switcher, .lock, .screenshot, .record, .send, .notes]
        let keep = order.filter(wanted.contains)
        var shown: [Control] = []
        for control in keep where measure(shown + [control]) <= width { shown.append(control) }
        let ordered = Control.allCases.filter(shown.contains)
        return (ordered, hasDivider(ordered))
    }

    static func measure(_ controls: [Control]) -> CGFloat {
        let views = controls.count + (hasDivider(controls) ? 1 : 0)
        let widths = controls.reduce(0) { $0 + $1.width } + (hasDivider(controls) ? divider : 0)
        return widths + spacing * CGFloat(max(views - 1, 0)) + inset * 2
    }

    private static func hasDivider(_ controls: [Control]) -> Bool {
        controls.contains(where: \.isHardware) && controls.contains { !$0.isHardware }
    }
}
