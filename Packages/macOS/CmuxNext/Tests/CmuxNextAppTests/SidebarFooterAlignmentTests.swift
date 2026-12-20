import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// The footer's avatar and plus share a center line at every density.
@MainActor @Suite(.serialized, .closesItsWindows) struct SidebarFooterAlignmentTests {
    struct Harness {
        let sidebar: SidebarView
        let window: NSWindow

        func settle() {
            sidebar.renderNow()
            sidebar.needsLayout = true
            sidebar.layoutSubtreeIfNeeded()
        }

        func frame(of view: NSView) -> NSRect { sidebar.convert(view.bounds, from: view) }
    }

    private func make(width: CGFloat) async -> Harness {
        _ = NSApplication.shared
        let model = SidebarModel()
        model.profileAvatar = .account(name: "leo@cmux.com")
        let sidebar = SidebarView(model: model, design: DesignSettings())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 600), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = sidebar
        sidebar.frame = NSRect(x: 0, y: 0, width: width, height: 600)
        let harness = Harness(sidebar: sidebar, window: window)
        for _ in 0..<20 {
            harness.settle()
            if sidebar.footerBand.profileControl != nil { break }
            await Task.yield()
        }
        harness.settle()
        return harness
    }

    struct Case: CustomTestStringConvertible, Sendable {
        let density: SidebarDensity
        let width: CGFloat
        var testDescription: String { "\(density) \(Int(width))" }
    }

    nonisolated static let cases: [Case] = SidebarDensity.allCases.flatMap { density in
        [Case(density: density, width: 240), Case(density: density, width: 120)]
    }

    @Test(arguments: cases) func theAccountAndPlusShareOneLineAboveTheBottomMargin(_ c: Case) async throws {
        let saved = DesignSettings.shared.sidebarSections.density
        DesignSettings.shared.sidebarSections.density = c.density
        defer { DesignSettings.shared.sidebarSections.density = saved }
        let h = await make(width: c.width)
        defer { h.window.close() }
        let control = try #require(h.sidebar.footerBand.profileControl?.view)
        control.layoutSubtreeIfNeeded()
        let chip = h.frame(of: control)
        let circle = h.sidebar.convert(control.avatarView.circleFrame, from: control.avatarView)
        let search = h.frame(of: h.sidebar.createButton)
        try #require(!h.sidebar.createButton.isHidden, "the Create button shows")

        #expect(abs(search.midY - circle.midY) <= 0.25, "plus off the avatar's center \(circle)")
        #expect(abs(circle.midY - chip.midY) <= 0.25, "the avatar \(circle) off the chip's center \(chip)")
        if control.titleFrame.height > 0 {
            let title = h.sidebar.convert(control.titleFrame, from: control)
            #expect(abs(title.midY - circle.midY) <= 0.5, "name \(title) off the avatar's center \(circle)")
        }

        // The avatar is the sidebar's icon box (16 pt at compact), as before #23757 (Lawrence
        // 2026-10-21: "bottom footer thing too big, revert to old icon sizes"), centered in its
        // square. The Create button holds the row's right end (Lawrence 2026-10-27: "move the bottom-left
        // search thing to the right side", f004cef0aa9) on the list rows' trailing column, clear of the
        // resize band (#27954: it no longer mirrors the avatar's inset), and never covers the avatar's
        // square when the row is too narrow for both.
        #expect(abs(circle.width - SidebarStyle.iconBox) <= 0.25, "avatar \(circle) is not the icon box \(SidebarStyle.iconBox)")
        #expect(abs(circle.midX - chip.midX) <= 0.25, "avatar \(circle) off its square's center \(chip)")
        let column = SidebarStyle.trailingColumnFrame(sidebarWidth: h.sidebar.bounds.width, centerY: 0, side: search.width).minX
        let searchX = max(chip.maxX, column)
        #expect(abs(search.minX - searchX) <= 0.5, "search \(search) not at the row's right end \(searchX) (avatar \(chip))")
        #expect(search.minX >= chip.maxX - 0.25, "search \(search) covers the avatar's square \(chip)")

        // The line's taller control ends exactly the bottom margin above the window's edge (flipped: maxY is the bottom).
        // The margin is whole device pixels, rounded up: a density's half-point margin (#44449) is 3.5 pt on a 2x screen
        // and 4 on a 1x one, where the line cannot end between two pixels (`SidebarFooterBand.bottomMargin`).
        let lineBottom = max(search.maxY, chip.maxY)
        let scale = h.window.backingScaleFactor
        let floor = h.sidebar.bounds.maxY - (SidebarStyle.bottomInset * scale).rounded(.up) / scale
        #expect(abs(lineBottom - floor) <= 0.25, "the footer line ends at \(lineBottom), the margin at \(floor)")
    }

    /// Compact footer is one slim row: the pinned line is the sidebar row's height with no extra
    /// padding under it (the Create button is the row's height too), so the whole bottom stack
    /// from the list's edge to the window's bottom is the row plus the margin.
    @Test(arguments: cases) func theFooterIsOneRowWithNoPaddingUnderIt(_ c: Case) async throws {
        let saved = DesignSettings.shared.sidebarSections.density
        DesignSettings.shared.sidebarSections.density = c.density
        defer { DesignSettings.shared.sidebarSections.density = saved }
        let h = await make(width: c.width)
        defer { h.window.close() }
        _ = try #require(h.sidebar.footerBand.profileControl?.view)
        let line = h.sidebar.footerRegion.frame
        let rowHeight = Metrics.sidebarRowHeight
        // Landed red on purpose (2c7da92698d: "Red until the margin token moves"): the footer line is
        // still taller than the row (29 pt compact, 32 pt comfortable) and the margin still 8 pt. A known
        // issue keeps the target's other tests readable meanwhile; once the margin and line change land,
        // no issue is recorded, Swift Testing fails "known issue was not recorded", and this wrapper goes.
        withKnownIssue("the footer line and its 4 pt margin are not built yet (2c7da92698d)") {
            // Half a point of slack for pixel snapping.
            #expect(line.height <= rowHeight + 0.5, "footer line \(line.height) pt is taller than the row \(rowHeight) pt")
            let reserve = h.sidebar.bounds.maxY - line.minY
            // The margin is the 4 pt grid step (Metrics.space2 at compact), was 8 pt (space4).
            #expect(SidebarStyle.bottomInset == Metrics.space2, "margin \(SidebarStyle.bottomInset) pt is not the 4 pt step \(Metrics.space2)")
            #expect(reserve <= rowHeight + Metrics.space2 + 0.5, "bottom reserve \(reserve) pt exceeds row + 4 pt margin")
        }
    }
}
