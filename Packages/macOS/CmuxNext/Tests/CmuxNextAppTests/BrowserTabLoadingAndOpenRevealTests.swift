import AppKit
@testable import CmuxNextApp
import CmuxNextDesign
@testable import CmuxNextTabs
import CmuxNextTestSupport
import QuartzCore
import Testing

/// Leo 2026-12-12:
/// 1. Browser page loading puts its spinner in the leading favicon slot (not the trailing cluster) and grows the
///    favicon back in when loading finishes, while agent tabs keep their identity icon on the left and working
///    spinner on the right.
/// 2. Opening a background tab at the trailing edge ("at the caboose") of an overflowing tab strip scrolls the new
///    tab into view on the open tween so existing tabs slide left and the newly opened tab is visibly shown.
@MainActor @Suite(.serialized, .closesItsWindows) struct BrowserTabLoadingAndOpenRevealTests {
    private static let favicon: TabImage = {
        let context = CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 0.9, green: 0.1, blue: 0.1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        return TabImage(context.makeImage()!)
    }()

    private static func iconFrame(_ cell: TabCell) -> CGRect {
        let icon = cell.iconLayer
        return CGRect(x: icon.position.x - icon.bounds.width / 2, y: icon.position.y - icon.bounds.height / 2,
                      width: icon.bounds.width, height: icon.bounds.height)
    }

    // MARK: - Browser loading in leading favicon slot vs agent working on the right

    @Test func browserLoadingReplacesLeadingFaviconWhileAgentWorkingStaysTrailing() throws {
        var browser = TabItem(id: TabID("yt"), title: "YouTube", icon: .browser)
        BrowserTabIconState.throbber(waiting: false).apply(to: &browser)
        #expect(browser.isBusy)
        #expect(browser.showsLoadingInIconSlot)

        let browserCell = TabCell(item: browser)
        browserCell.frame = CGRect(x: 0, y: 0, width: 220, height: 32)
        browserCell.layoutLayers()

        let browserSpinner = try #require(browserCell.spinnerLayer, "loading browser tab must show a spinner")
        let browserIcon = Self.iconFrame(browserCell)
        #expect(browserCell.iconLayer.opacity == 0, "loading spinner should replace the favicon while loading")
        #expect(browserSpinner.layer.opacity == 1)
        #expect(abs(browserSpinner.frame.midX - browserIcon.midX) <= 1.0,
                "browser spinner \(browserSpinner.frame) should sit in the leading favicon slot \(browserIcon)")
        #expect(browserSpinner.frame.maxX <= browserCell.titleLayer.frame.minX,
                "browser spinner should sit left of the title, not in the trailing cluster")

        // Hovering a titled loading browser tab shows the close button on the right without hiding the leading spinner.
        browserCell.isHovered = true
        #expect(browserCell.closeButtonRect != nil)
        #expect(browserSpinner.layer.opacity == 1, "hovering the trailing x must not hide the leading favicon spinner")

        // Agent tabs keep their identity icon on the left and their working spinner on the right.
        var agent = TabItem(id: TabID("claude"), title: "Claude", icon: .agentMark("claude"))
        agent.indicator = .working(progress: nil)
        #expect(!agent.showsLoadingInIconSlot)
        let agentCell = TabCell(item: agent)
        agentCell.frame = CGRect(x: 0, y: 0, width: 220, height: 32)
        agentCell.layoutLayers()
        let agentSpinner = try #require(agentCell.spinnerLayer)
        #expect(agentCell.iconLayer.opacity == 1, "agent icon stays visible on the left while working")
        #expect(agentSpinner.frame.minX > agentCell.bounds.midX, "agent working spinner stays on the right")
    }

    @Test func browserFaviconGrowsInWhenLoadingFinishesAndRespectsReduceMotion() throws {
        let speed = DesignSettings.shared.animationSpeed
        DesignSettings.shared.animationSpeed = .fast
        defer { DesignSettings.shared.animationSpeed = speed }
        Motion.reduceMotionOverride = false
        defer { Motion.reduceMotionOverride = nil }

        var loading = TabItem(id: TabID("yt"), title: "YouTube", icon: .browser)
        BrowserTabIconState.throbber(waiting: false).apply(to: &loading)
        let cell = TabCell(item: loading)
        cell.frame = CGRect(x: 0, y: 0, width: 220, height: 32)
        cell.layoutLayers()
        let leadingIcon = Self.iconFrame(cell)
        try #require(cell.spinnerLayer != nil)

        var loaded = TabItem(id: TabID("yt"), title: "YouTube", icon: .browser)
        BrowserTabIconState.favicon(Self.favicon).apply(to: &loaded)
        cell.update(item: loaded)

        #expect(cell.iconLayer.opacity == 1, "favicon must be visible once loading finishes")
        #expect(cell.iconLayer.animation(forKey: "transform") != nil, "favicon should animate growing into place")
        #expect(cell.iconLayer.animation(forKey: "opacity") != nil, "favicon should fade in as it grows")
        if let exiting = cell.spinnerLayer {
            #expect(cell.spinnerExitsInIconSlot, "leaving browser spinner must stay in the leading slot, never jump right")
            #expect(abs(exiting.frame.midX - leadingIcon.midX) <= 1.0)
        }

        // Under Reduce Motion nothing moves or scales: the spinner fades out where it is.
        Motion.reduceMotionOverride = true
        let rmCell = TabCell(item: loading)
        rmCell.frame = CGRect(x: 0, y: 0, width: 220, height: 32)
        rmCell.layoutLayers()
        let rmPlace = try #require(rmCell.spinnerLayer).frame
        rmCell.update(item: loaded)
        if let exiting = rmCell.spinnerLayer {
            #expect(exiting.layer.opacity == 0, "the spinner is on its way out")
            #expect(exiting.layer.animation(forKey: "transform") == nil, "Reduce Motion skips the spinner's scale")
            #expect(exiting.frame == rmPlace, "the spinner fades in its place")
        }
        #expect(rmCell.iconLayer.opacity == 1)
        #expect(rmCell.iconLayer.animation(forKey: "transform") == nil, "Reduce Motion skips favicon scale animation")
    }

    // MARK: - Background tab opened at the end of an overflowing strip

    @Test func backgroundTabScrollMathRevealsTargetWhileKeepingSelectedAnchorVisible() {
        let anchor = TabLayoutSlot(id: TabID("selected"), x: 3900, width: 100, isPinned: false)
        let firstBg = TabLayoutSlot(id: TabID("bg1"), x: 4000, width: 100, isPinned: false)
        let scrolled = TabScrollMath.offsetRevealingBackground(
            firstBg, keeping: anchor, current: 3150, contentWidth: 4100, viewportWidth: 850, margin: 20
        )
        #expect(scrolled == 3250, "expected strip to scroll 100 pt right to show bg1, got \(scrolled)")

        // After many background tabs, the anchor (selected tab) stays visible instead of scrolling off the left.
        let farBg = TabLayoutSlot(id: TabID("bg12"), x: 5100, width: 100, isPinned: false)
        let clamped = TabScrollMath.offsetRevealingBackground(
            farBg, keeping: anchor, current: 3150, contentWidth: 5200, viewportWidth: 850, margin: 20
        )
        #expect(clamped <= anchor.x - 20 + 0.5, "selected anchor must stay in view, got offset \(clamped)")
        #expect(clamped > 3150)
    }

    private func isInView(_ id: TabID, _ strip: TabStripView) -> Bool {
        guard let slot = strip.result.slot(id) else { return false }
        let minX = slot.x - strip.scrollOffset
        let maxX = slot.maxX - strip.scrollOffset
        return minX >= -0.5 && maxX <= strip.viewportWidth + 0.5
    }

    @Test func openingBackgroundTabAtTheEndOfOverflowingStripScrollsItIntoView() throws {
        DesignSettings.shared.tabOverflow = .shrink
        let count = 40
        let tabs = (0..<count).map { TabItem(id: TabID("tab\($0)"), title: "Tab \($0)") }
        let lastID = TabID("tab\(count - 1)")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 854, height: 40), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        defer { window.closeAfterTest() }
        let model = TabStripModel(tabs: tabs, selectedID: lastID)
        let strip = TabStripView(model: model)
        strip.dragsWindowFromEmptySpace = false
        strip.frame = NSRect(x: 0, y: 0, width: 854, height: TabStripView.preferredHeight)
        window.contentView = strip
        strip.layoutSubtreeIfNeeded()
        strip.layoutSubtreeIfNeeded()

        try #require(strip.result.isOverflowing, "40 tabs in 854 pt must overflow")
        let beforeOffset = strip.scrollOffset
        try #require(isInView(lastID, strip), "last tab must start in view at the trailing edge")

        // Middle-clicking a link from the last tab inserts a background tab right after it without changing selection.
        let bg1 = TabID("bg1")
        model.tabs.append(TabItem(id: bg1, title: "Background 1"))
        strip.syncFromModel()

        #expect(model.selectedID == lastID, "background open keeps selection on the current tab")
        #expect(strip.scrollOffset > beforeOffset,
                "opening a background tab at the end must scroll the strip (\(beforeOffset) -> \(strip.scrollOffset))")
        #expect(isInView(bg1, strip), "newly opened background tab must be visible in the strip")
        #expect(isInView(lastID, strip), "the active tab beside it must remain visible")

        // A second background open at the end also reveals cleanly while keeping the active tab visible.
        let afterFirst = strip.scrollOffset
        let bg2 = TabID("bg2")
        model.tabs.append(TabItem(id: bg2, title: "Background 2"))
        strip.syncFromModel()
        #expect(strip.scrollOffset > afterFirst)
        #expect(isInView(bg2, strip))
        #expect(isInView(lastID, strip))
    }

    @Test func backgroundTabAppendedFarFromScrolledStartDoesNotYankViewport() throws {
        DesignSettings.shared.tabOverflow = .shrink
        let count = 40
        let tabs = (0..<count).map { TabItem(id: TabID("tab\($0)"), title: "Tab \($0)") }
        let firstID = TabID("tab0")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 854, height: 40), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        defer { window.closeAfterTest() }
        let model = TabStripModel(tabs: tabs, selectedID: firstID)
        let strip = TabStripView(model: model)
        strip.dragsWindowFromEmptySpace = false
        strip.frame = NSRect(x: 0, y: 0, width: 854, height: TabStripView.preferredHeight)
        window.contentView = strip
        strip.layoutSubtreeIfNeeded()
        strip.layoutSubtreeIfNeeded()

        try #require(strip.result.isOverflowing)
        try #require(strip.scrollOffset == 0)

        model.tabs.append(TabItem(id: TabID("farBg"), title: "Far Background"))
        strip.syncFromModel()
        #expect(strip.scrollOffset == 0, "unrelated tab appended far off-screen must not yank the scroll offset")
    }
}
