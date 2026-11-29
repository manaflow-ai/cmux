public import AppKit
public import CmuxNextDesignTokens

/// The one horizontal line of a minimal window's top row (Leo 2026-11-07: "align the top bit of the
/// sidebar with the tabs/vice versa"): the traffic lights, the toolbar band (sidebar toggle, Back,
/// Forward), the sidebar's + and the top row's tab pills all center on it, at every density.
/// Debug Settings `chrome.topRowLine` keeps the variants measured for the change:
public nonisolated enum TopRowLineLook: String, Sendable, CaseIterable, Hashable, TunableChoice {
    /// The default: the main pane's card keeps the gutter at the top as at the sides, so its corner
    /// is concentric with the window's (Lawrence 2026-11-07: "concentricity padding on top of tabbar
    /// is bad", "make it all concentric with macos windows by default"). The top row's pills sit in
    /// their strip as in every other row, and the toolbar band, the sidebar's + and the pane's
    /// buttons center on the pills' line. The traffic lights move onto it too (``TrafficLightsLine``).
    case concentric
    /// Everything centers on the traffic lights' line, the one line the window cannot
    /// move; the main pane's card moves down to bring the top row's pills to it, and the pills keep
    /// equal gaps above and below them (#38054). Where the card cannot reach it, the line is the pills'.
    case lights
    /// The controls follow the tabs: the band and the + center on the line the top-row pills keep on
    /// their own padding (the pane padding above the strip plus the pill's inset, `PaneChromeMetrics`;
    /// the traffic lights move onto it, ``TrafficLightsLine``).
    case tabs
    /// One titlebar height: the band, the + and the pills center on the middle of the
    /// `titlebarHeight` row (the traffic lights move onto it, ``TrafficLightsLine``).
    case titlebar
    /// The look before 2026-11-07: the band and the + on the lights' line, the pills where their
    /// strip's own padding puts them.
    case off

    /// The look's title, from cmux-design-core (`window.topRowLooks`).
    public var tunableTitle: String { Self.titles[rawValue] ?? rawValue }

    public static let tunable = Tunable<TopRowLineLook>.choice(
        "chrome.topRowLine", .sidebar, "Top row line",
        help: "The line the traffic lights, the toolbar band, the sidebar's + and the top row's tabs share (Leo 2026-11-07).",
        default: .concentric, code: "TopRowLineLook.tunable")

    /// `window.topRowLooks`: each look's title (the key and default stay literal above for the defaults guard).
    private nonisolated struct Looks: Decodable, Sendable {
        struct Look: Decodable, Sendable {
            let raw: String
            let title: String
        }

        let looks: [Look]
    }

    private static let titles: [String: String] = {
        let reply = DesignCore().value("window.topRowLooks", [String: String](), as: Looks.self, else: Looks(looks: []))
        return Dictionary(uniqueKeysWithValues: reply.looks.map { ($0.raw, $0.title) })
    }()
}

nonisolated extension TopRowLineLook: Codable {}

/// The branch ``WindowTitlebar/topRowLine(in:look:)`` takes (`window.topRowLineSource`).
nonisolated enum TopRowLineSource: String, Decodable, Sendable {
    case none, target, floatingStrip, concentric, reached
}

/// The facts the top row's line ops read (`window.topRowLineSource`, `window.topRowEvensPillGaps`).
private nonisolated struct TopRowLineFacts: Encodable {
    let look: TopRowLineLook
    let hasTarget: Bool
    let floatingPanes: Bool
}

/// `window.topRowResolve`'s request.
private nonisolated struct TopRowResolveRequest: Encodable {
    let look: TopRowLineLook
    let lightsCenterY, tabsCenterY, titlebarHeight, concentricCardTop: CGFloat
}

/// `window.topRowControlTop`'s request.
private nonisolated struct TopRowControlTopRequest: Encodable {
    let centerY, side, scale: CGFloat
}

/// `window.topRowCardTop`'s request (`CardTopInputs`): the strip's facts, read from AppKit and the tokens.
private nonisolated struct TopRowCardTopInputs: Encodable {
    let look: TopRowLineLook
    let floatingPanes: Bool
    let gutter: CGFloat
    /// The window is titled and not full screen (``Metrics/windowEdgeInset(_:in:)`` applies).
    let edged: Bool
    let rimHeight, keepCentering, centered, stripHeight, tabHeight, snappedPadding, scale: CGFloat
}

/// The top row's line, from the window's top edge, and where a top-row strip puts its pills on it.
/// Pure, so `TopRowAlignmentTests` holds the lines with fixed numbers at every density.
public nonisolated struct TopRowLine: Equatable, Sendable {
    /// The line's distance from the window's top edge.
    public var centerY: CGFloat

    public init(centerY: CGFloat) { self.centerY = centerY }

    /// The line for `look`: the lights' center (`lights`, `off`), the pill center the top row's tabs
    /// keep on their own padding (`tabs`, ``tabsCenterY(_:scale:)``), that center below a card
    /// `concentricCardTop` down (`concentric`, the gutter), or the titlebar row's middle (`titlebar`).
    public static func resolve(_ look: TopRowLineLook, lightsCenterY: CGFloat, tabsCenterY: CGFloat,
                               titlebarHeight: CGFloat, concentricCardTop: CGFloat = 0) -> TopRowLine {
        TopRowLine(centerY: DesignCore().value("window.topRowResolve", TopRowResolveRequest(
            look: look, lightsCenterY: lightsCenterY, tabsCenterY: tabsCenterY, titlebarHeight: titlebarHeight,
            concentricCardTop: concentricCardTop), else: lightsCenterY))
    }

    /// The pill center, from the cell's top (the window's top for the top row), where the tabs sit on
    /// their own padding: the pane padding above the strip, the pill's inset in it, half the pill.
    /// The `tabs` variant puts the card's top at 0 with it, so the strip's pills keep exactly this.
    public static func tabsCenterY(_ metrics: PaneChromeMetrics, scale: CGFloat) -> CGFloat {
        metrics.tabGap(scale: scale) + metrics.tabHeight / 2
    }

    /// The line the top row's pills reach with the card's top `cardTop` down: their center
    /// (`PaneChromeMetrics.topRowPillCenter`). The pills keep equal gaps above and below and only the
    /// card moves to reach a line (#38054), so a line the card cannot reach (Comfortable and
    /// Spacious, whose pills center below the lights' line with the card at the window's top) gives
    /// way to the pills': the toolbar band, the sidebar's + and the pane's buttons stay on the tabs'
    /// line, and the traffic lights move onto it (``TrafficLightsLine``).
    public func reached(by metrics: PaneChromeMetrics, cardTop: CGFloat, rim: CGFloat = 0, scale: CGFloat) -> TopRowLine {
        TopRowLine(centerY: metrics.topRowPillCenter(cardTop: cardTop, rim: rim, scale: scale))
    }

    /// The default (``TopRowLineLook/concentric``) line of a window whose top row's strip starts under a `rim` pt lit
    /// rim: the pills' center with the one strip padding above them (``WindowTitlebar/topRowStripCardTop(in:)``). The
    /// window's line is this one (``WindowTitlebar/topRowLine(in:look:)``); pure, so a test holds it at 2x on a 1x Mac.
    public static func concentric(_ metrics: PaneChromeMetrics, rim: CGFloat, scale: CGFloat) -> TopRowLine {
        TopRowLine(centerY: metrics.topRowPillCenter(cardTop: rim, rim: rim, scale: scale))
    }

    /// A control `side` tall centered on the line, its top from the window's top, on the pixel grid.
    public func controlTop(side: CGFloat, scale: CGFloat) -> CGFloat {
        DesignCore().value("window.topRowControlTop", TopRowControlTopRequest(centerY: centerY, side: side, scale: scale),
                           else: centerY - side / 2)
    }
}

@MainActor
extension WindowTitlebar {
    /// The top row's line in `window`, from its top edge, under a minimal titlebar with the traffic
    /// lights showing and the tab bars on top; nil otherwise (the callers keep their own row middle).
    /// The line is where the top row's pills come to rest (``TopRowLine/reached(by:cardTop:scale:)``):
    /// the variant's line when the card can move to it, else the pills' own center. `off` keeps the
    /// lights' line (the look before 2026-11-07); floating panes report the pills' center in their
    /// own cards, which sit the gutter and a pane padding down.
    public static func topRowLine(in window: NSWindow, look: TopRowLineLook = TopRowLineLook.tunable.value) -> TopRowLine? {
        let target = targetTopRowLine(in: window, look: look)
        let facts = TopRowLineFacts(look: look, hasTarget: target != nil, floatingPanes: Metrics.floatingPanes)
        let source = DesignCore().value("window.topRowLineSource", facts, as: TopRowLineSource.self, else: .target)
        guard let target, source != .none else { return nil }
        let scale = window.backingScaleFactor
        let row = topRowMetrics(scale: scale)
        switch source {
        case .none, .target:
            return target
        case .floatingStrip:
            let stripTop = Metrics.mainPaneGutter + PaneChromeMetrics.snap(Metrics.panePadding, scale)
            return TopRowLine(centerY: stripTop + row.pillTop(scale: scale) + row.tabHeight / 2)
        case .concentric:
            // The top row's strip starts under the window's rim (``topRowStripCardTop(in:)``), so its pills keep the one
            // strip padding above them as below them and beside the first: the line is theirs.
            return TopRowLine.concentric(row, rim: topRowStripCardTop(in: window), scale: scale)
        case .reached:
            let card = topRowCardTop(centeringPillOn: target.centerY, gutter: Metrics.mainPaneGutter, in: window, look: look)
            return target.reached(by: row, cardTop: card, rim: topRowRim(in: window), scale: scale)
        }
    }

    /// Whether the top row's strips center their pills between the window's top edge and the divider
    /// under the row (#38054): a minimal window with the tab bars on top and the lights showing, a
    /// line variant other than `off`, and no floating panes (each of those pills centers in its own card).
    public static func topRowEvensPillGaps(in window: NSWindow) -> Bool {
        let look = TopRowLineLook.tunable.value
        let facts = TopRowLineFacts(look: look, hasTarget: targetTopRowLine(in: window, look: look) != nil,
                                    floatingPanes: Metrics.floatingPanes)
        return DesignCore().value("window.topRowEvensPillGaps", facts, else: false)
    }

    /// The variant's line before the card's limits (``topRowLine(in:look:)``): what the card's top aims for.
    static func targetTopRowLine(in window: NSWindow, look: TopRowLineLook = TopRowLineLook.tunable.value) -> TopRowLine? {
        let settings = DesignSettings.shared
        guard settings.titlebar == .minimal, settings.tabBarPosition == .top,
              let lights = trafficLightsFrame(in: window), let content = window.contentView else { return nil }
        let lightsCenter = content.bounds.maxY - content.convert(lights, from: nil).midY
        return TopRowLine.resolve(look, lightsCenterY: lightsCenter,
                                  tabsCenterY: TopRowLine.tabsCenterY(.current, scale: window.backingScaleFactor),
                                  titlebarHeight: Metrics.titlebarHeight,
                                  concentricCardTop: Metrics.floatingPanes ? Metrics.mainPaneGutter : topRowStripCardTop(in: window))
    }

    /// The main pane card's top under a minimal titlebar with the tab bars on top: the window's lit rim (``topRowRim(in:)``),
    /// so the top row's strip, and the one strip padding inside it, start at the window's visible top edge. The user,
    /// 2026-11-19: "top padding is not equal to left padding for the tab" and "space between omnibar/content is same as
    /// space between omnibar and tab, (which is coincidentally same as space between tabs and top)". The card's 6 pt gutter
    /// above the strip had added to the gap above the tabs alone (6.5 pt over Compact's tabs against 2.5 beside them).
    /// The gutter stays at the card's sides and bottom; the flush corner's card (``CornerFlushChrome``) starts here too.
    public static func topRowStripCardTop(in window: NSWindow) -> CGFloat {
        topRowRim(in: window)
    }

    /// The live pane chrome with the strip as tall as panes lay it out (`resolvedStripHeight`, a device
    /// pixel under the token when the room around the pill does not split evenly).
    static func topRowMetrics(scale: CGFloat) -> PaneChromeMetrics {
        let current = PaneChromeMetrics.current
        return PaneChromeMetrics(stripHeight: current.resolvedStripHeight(scale: scale), tabHeight: current.tabHeight,
                                 panePadding: current.panePadding, outlinedContent: current.outlinedContent)
    }

    /// The main pane card's top under a minimal titlebar with the top row's pills aiming for
    /// `centerY`: as far down as centers them on it with equal gaps (`PaneChromeMetrics.cardTop`),
    /// never more than `gutter`, never over the window's lit rim; floating panes keep the gutter, and
    /// `off` keeps the strip's own centering (`PaneChromeMetrics.cardTopKeepingStripCentering`).
    public static func topRowCardTop(centeringPillOn centerY: CGFloat, gutter: CGFloat, in window: NSWindow,
                                     look: TopRowLineLook = TopRowLineLook.tunable.value) -> CGFloat {
        let scale = window.backingScaleFactor
        let row = topRowMetrics(scale: scale), floor = topRowRim(in: window)
        let inputs = TopRowCardTopInputs(look: look, floatingPanes: Metrics.floatingPanes, gutter: gutter,
                            edged: window.styleMask.contains(.titled) && !window.styleMask.contains(.fullScreen),
                            rimHeight: PaneTabRowRim.height,
                            keepCentering: PaneChromeMetrics.current.cardTopKeepingStripCentering(centeringPillOn: centerY, scale: scale),
                            centered: row.cardTop(centeringPillOn: centerY, rim: floor, scale: scale),
                            stripHeight: row.stripHeight, tabHeight: row.tabHeight,
                            snappedPadding: PaneChromeMetrics.snap(row.panePadding, scale), scale: scale)
        return DesignCore().value("window.topRowCardTop", inputs, else: gutter)
    }

    /// The lit rim along `window`'s top edge (``PaneTabRowRim``), 0 for a fullscreen or borderless window:
    /// the top row's gap above its pills starts under it (``PaneChromeMetrics/pillTop(stripTop:rim:scale:)``).
    public static func topRowRim(in window: NSWindow) -> CGFloat {
        Metrics.windowEdgeInset(0, in: window)
    }

    /// Lays out every view of `window` again: the sidebar (every window has one) calls it when Debug Settings picks
    /// another line, since the strips, the toolbar band, the sidebar's + and the card top all read
    /// the line in `layout()`. One walk per change of a Debug setting, never per frame.
    public static func layOutTopRowAgain(in window: NSWindow) {
        func mark(_ view: NSView) {
            view.needsLayout = true
            view.subviews.forEach(mark)
        }
        window.contentView.map(mark)
    }
}
