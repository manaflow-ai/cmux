import CoreGraphics
import Foundation

/// Where a docked DevTools sits in a CEF tab's content view, and its size.
/// Pure geometry in the content view's coordinates (not flipped: y grows
/// upward, so "bottom" is y = 0). The last dock side and sizes are
/// remembered for the next DevTools.
///
/// Chrome 156: DevTools first opens docked right, 555 pt wide; docked at
/// the bottom it is 300 pt tall (the DevTools frontend's split defaults,
/// measured on Chrome 156.0.8078.80: lane R `V-devtools-default.png` and
/// `V-devtools-bottom.png`). A size is points, not a share of the pane: as
/// in Chrome, a window resize changes the page and keeps the DevTools size.
nonisolated struct CEFDevToolsLayout: Hashable, Sendable {
    var dock: BrowserDevToolsDock = .right
    /// DevTools height in points (bottom dock).
    var bottomHeight: Double = Self.defaultBottomHeight
    /// DevTools width in points (left and right dock).
    var sideWidth: Double = Self.defaultSideWidth

    /// Chrome's first DevTools height at the bottom.
    static let defaultBottomHeight: Double = 300
    /// Chrome's first DevTools width at the side.
    static let defaultSideWidth: Double = 555

    /// The drawn divider line between page and DevTools.
    static let lineThickness: CGFloat = 1
    /// How far past the line, into page and DevTools, the divider still
    /// takes the mouse.
    static let grabOutset: CGFloat = 3
    /// Chrome's minimums (DevTools frontend: `InspectedPagePlaceholder` 150 x 150, `InspectorView`
    /// MIN_INSPECTOR_WIDTH_HORIZONTAL_DRAWER 250 and MIN_INSPECTOR_HEIGHT 72), applied as its
    /// `SplitWidget` applies them (``devToolsExtent(wanted:extent:minDevTools:)``).
    static let minPage: CGFloat = 150
    static let minSideDevTools: CGFloat = 250
    static let minBottomDevTools: CGFloat = 72

    struct Frames: Hashable, Sendable {
        var page: CGRect
        /// Zero when DevTools is not docked in the content view.
        var devTools: CGRect
        /// The drawn line.
        var line: CGRect
        /// The line plus `grabOutset` on each side (the divider's frame).
        var grab: CGRect
    }

    /// Frames for `bounds`. With DevTools closed or in its own window the
    /// page fills the bounds.
    func frames(in bounds: CGRect, devToolsDocked: Bool) -> Frames {
        guard devToolsDocked, dock.isDocked else {
            return Frames(page: bounds, devTools: .zero, line: .zero, grab: .zero)
        }
        let line = Self.lineThickness
        let outset = Self.grabOutset
        switch dock {
        case .right:
            let size = Self.devToolsExtent(wanted: sideWidth, extent: bounds.width, minDevTools: Self.minSideDevTools)
            let devTools = CGRect(x: bounds.maxX - size, y: bounds.minY, width: size, height: bounds.height)
            let lineRect = CGRect(x: devTools.minX - line, y: bounds.minY, width: line, height: bounds.height)
            let page = CGRect(x: bounds.minX, y: bounds.minY, width: max(lineRect.minX - bounds.minX, 0), height: bounds.height)
            return Frames(page: page, devTools: devTools, line: lineRect, grab: lineRect.insetBy(dx: -outset, dy: 0))
        case .left:
            let size = Self.devToolsExtent(wanted: sideWidth, extent: bounds.width, minDevTools: Self.minSideDevTools)
            let devTools = CGRect(x: bounds.minX, y: bounds.minY, width: size, height: bounds.height)
            let lineRect = CGRect(x: devTools.maxX, y: bounds.minY, width: line, height: bounds.height)
            let page = CGRect(x: lineRect.maxX, y: bounds.minY, width: max(bounds.maxX - lineRect.maxX, 0), height: bounds.height)
            return Frames(page: page, devTools: devTools, line: lineRect, grab: lineRect.insetBy(dx: -outset, dy: 0))
        case .bottom, .window:
            let size = Self.devToolsExtent(wanted: bottomHeight, extent: bounds.height, minDevTools: Self.minBottomDevTools)
            let devTools = CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: size)
            let lineRect = CGRect(x: bounds.minX, y: devTools.maxY, width: bounds.width, height: line)
            let page = CGRect(x: bounds.minX, y: lineRect.maxY, width: bounds.width, height: max(bounds.maxY - lineRect.maxY, 0))
            return Frames(page: page, devTools: devTools, line: lineRect, grab: lineRect.insetBy(dx: 0, dy: -outset))
        }
    }

    /// DevTools size along the dock axis, as Chrome's DevTools split sizes it
    /// (devtools-frontend `SplitWidget.#applyConstraints`): `wanted` points
    /// between DevTools' minimum and the room the page's minimum leaves; in a
    /// pane too small for both, the page keeps its minimum and DevTools gets
    /// the rest (Chrome's narrow window). A wanted size is kept, so a wider
    /// pane gives it back.
    static func devToolsExtent(wanted: Double, extent: CGFloat, minDevTools: CGFloat) -> CGFloat {
        // The room left beside the page's minimum, rounded down so a fractional pane never leaves the page under it.
        let room = (max(extent - lineThickness, 0) - minPage).rounded(.down)
        guard minDevTools <= room else { return max(room, 0) }
        return min(max(CGFloat(wanted).rounded(), minDevTools), room)
    }

    /// Moves the divider line to `point` (a drag), updating the size of the
    /// current dock side.
    mutating func dragDivider(to point: CGPoint, in bounds: CGRect) {
        switch dock {
        case .right:
            sideWidth = Double(Self.devToolsExtent(wanted: Double(bounds.maxX - point.x), extent: bounds.width, minDevTools: Self.minSideDevTools))
        case .left:
            sideWidth = Double(Self.devToolsExtent(wanted: Double(point.x - bounds.minX), extent: bounds.width, minDevTools: Self.minSideDevTools))
        case .bottom, .window:
            bottomHeight = Double(Self.devToolsExtent(wanted: Double(point.y - bounds.minY), extent: bounds.height, minDevTools: Self.minBottomDevTools))
        }
    }
}

extension CEFDevToolsLayout {
    /// Version 2: sizes in points (`side`, `height`). Version 1 kept shares of the pane (`right`, `bottom`), which
    /// are not read: a person's dock side carries over, the sizes start at Chrome's.
    private static let defaultsKey = "CmuxNextBrowser.devToolsLayout"

    /// The layout the next DevTools starts with (last used, per process
    /// user defaults).
    @MainActor static var remembered: CEFDevToolsLayout = load(from: .standard)

    @MainActor static func remember(_ layout: CEFDevToolsLayout) {
        remembered = layout
        UserDefaults.standard.set([
            "dock": layout.dock.rawValue, "height": layout.bottomHeight, "side": layout.sideWidth,
        ], forKey: defaultsKey)
    }

    /// Any stored size from 0 to 10000 is kept (a drag in a narrow pane stores a small one); `frames` clamps it to
    /// Chrome's minimums, as the frontend's split does.
    static func load(from defaults: UserDefaults) -> CEFDevToolsLayout {
        var layout = CEFDevToolsLayout()
        guard let stored = defaults.dictionary(forKey: defaultsKey) else { return layout }
        if let dock = (stored["dock"] as? String).flatMap(BrowserDevToolsDock.init(rawValue:)) { layout.dock = dock }
        if let height = stored["height"] as? Double, (0...10_000).contains(height) { layout.bottomHeight = height }
        if let side = stored["side"] as? Double, (0...10_000).contains(side) { layout.sideWidth = side }
        return layout
    }
}
