import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

/// Both update-card popovers (`.updatedNotes` on the "cmux Updated!" card and `.ready` on the
/// staged "Update Ready" card) are hover-only WebKit pages. Creating them during first-frame
/// sidebar layout launched a WebKit WebContent process before the launch window painted (a 2.67 s
/// main-thread hang on Restart to Update). These tests pin that neither hover popover is
/// materialized at configure/launch time, and that both materialize lazily on hover or explicit
/// open and open as soon as their page measures.
@MainActor
@Suite(.serialized)
struct UpdatePopoverLazyLoadTests {
    final class SpyIsland: SidebarSurfaceIsland {
        let kind: SidebarUpdateSurfaceKind
        let view = NSView()
        var contentHeight: CGFloat = 0
        var contentWidth: CGFloat = 280
        var onHeightChange: (() -> Void)?
        var onAction: (() -> Void)?
        var onDismiss: (() -> Void)?
        var closed = false

        init(kind: SidebarUpdateSurfaceKind) { self.kind = kind }
        func close() { closed = true }
        func report(height: CGFloat) {
            contentHeight = height
            onHeightChange?()
        }
    }

    final class SpySurfaces: SidebarUpdateSurfaces {
        var created: [SpyIsland] = []
        func island(_ kind: SidebarUpdateSurfaceKind) -> any SidebarSurfaceIsland {
            let made = SpyIsland(kind: kind)
            created.append(made)
            return made
        }
        func count(_ kind: SidebarUpdateSurfaceKind) -> Int { created.filter { $0.kind == kind }.count }
        func last(_ kind: SidebarUpdateSurfaceKind) -> SpyIsland? { created.last { $0.kind == kind } }
    }

    static let updatedCard = SidebarUpdatedCard(title: "Updated", whatsNewTitle: "See What's New", dismissLabel: "Close")
    static let readyCard = SidebarUpdateCard(
        title: "Update Ready",
        detail: "nightly 1234",
        buttonTitle: "Restart to Update",
        automaticUpdatesTitle: "Automatic Updates",
        automaticUpdates: true,
        notes: SidebarUpdateCard.Notes(headline: "Ready", keepsRunning: "Sessions keep running", whatsChangedTitle: nil, changes: [], moreTitle: nil)
    )

    static func makeWindow(content: NSView) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 320, height: 600),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = content
        content.frame = NSRect(x: 0, y: 0, width: 260, height: 600)
        return window
    }

    @Test func updatedNotesPopoverStaysUnbuiltUntilHoverOrExplicitOpen() throws {
        _ = NSApplication.shared
        let surfaces = SpySurfaces()
        let model = SidebarModel(sections: [])
        model.updatedCard = Self.updatedCard
        let sidebar = SidebarView(model: model, design: DesignSettings())
        let window = Self.makeWindow(content: sidebar)
        defer { window.close() }
        sidebar.updateSurfaces = surfaces
        let host = sidebar.updatedCardView
        host.configure(Self.updatedCard)
        sidebar.layoutSubtreeIfNeeded()

        #expect(surfaces.count(.updated) == 1, "the native Updated card builds as expected")
        #expect(surfaces.count(.updatedNotes) == 0, "the hover-only notes WebView must not be built during launch layout")
        #expect(host.notes.island == nil)

        // The Updated card draws once its own native island reports height.
        try #require(surfaces.last(.updated)).report(height: 52)
        sidebar.layoutSubtreeIfNeeded()
        #expect(surfaces.count(.updatedNotes) == 0, "laying out the visible Updated card still creates no notes WebView")

        // Hovering warms the notes page during openDelay.
        host.setHovered(true)
        #expect(surfaces.count(.updatedNotes) == 1, "first hover lazily materializes the notes page")
        let notesPage = try #require(surfaces.last(.updatedNotes))
        #expect(host.notes.island === notesPage)

        // Repeated hovers reuse the same page.
        host.setHovered(false)
        host.setHovered(true)
        #expect(surfaces.count(.updatedNotes) == 1)

        // An explicit show before height arrives defers cleanly and opens when height lands.
        host.notes.show(force: true)
        #expect(!host.notes.isShown, "an unmeasured page must not show an empty popover")
        notesPage.report(height: 140)
        #expect(host.notes.isShown, "pending forced show opens immediately once the page measures")

        // Emptying the notes page (height 0, e.g. nothing to preview) closes the popover instead of showing an empty shell.
        notesPage.report(height: 0)
        #expect(!host.notes.isShown, "a zero-height notes page must hide any open popover")

        // Dismissing closes and clears the lazy notes page.
        host.configure(nil)
        #expect(notesPage.closed)
        #expect(host.notes.island == nil)
    }

    @Test func stagedUpdateHighlightsStayUnbuiltUntilHoverOrShow() throws {
        _ = NSApplication.shared
        let surfaces = SpySurfaces()
        let model = SidebarModel(sections: [])
        model.updateCard = Self.readyCard
        let sidebar = SidebarView(model: model, design: DesignSettings())
        let window = Self.makeWindow(content: sidebar)
        defer { window.close() }
        sidebar.updateSurfaces = surfaces
        let cardView = sidebar.updateCardView
        cardView.configure(Self.readyCard)
        sidebar.layoutSubtreeIfNeeded()

        #expect(surfaces.count(.ready) == 0, "the hover-only staged highlights WebView must not be built at launch")
        #expect(cardView.highlights == nil)

        // Explicit show materializes the page; unmeasured height does not open an empty card.
        cardView.showNotes()
        #expect(surfaces.count(.ready) == 1, "explicit show lazily materializes the highlights page")
        let readyPage = try #require(surfaces.last(.ready))
        #expect(!cardView.notesAreShown, "an unmeasured highlights page must not show an empty popover")

        // Once measured, showNotes opens the popover.
        readyPage.report(height: 120)
        cardView.showNotes()
        #expect(cardView.notesAreShown)

        // Configuring nil tears it down cleanly.
        cardView.configure(nil)
        #expect(readyPage.closed)
        #expect(cardView.highlights == nil)
    }
}
