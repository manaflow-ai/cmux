import AppKit
import PDFKit
import Testing

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

/// Coverage for find in the PDF file preview: the app-level find dispatch must
/// reach a focused FilePreviewPanel in PDF mode, highlight every match,
/// step through them with wrap-around, and recount after the PDF reloads.
@MainActor
@Suite("File preview PDF find", .serialized)
struct FilePreviewPDFFindTests {
    @Test
    func findRoutesToFocusedPDFPreviewAndWrapsThroughMatches() throws {
        let pdfData = Self.pdfData("Needle one\nplain line\nneedle two\n")
        let fileURL = Self.temporaryPDFURL()
        try pdfData.write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let manager = TabManager()
        let workspace = manager.addWorkspace(select: true, eagerLoadTerminal: false)
        defer { workspace.teardownAllPanels() }
        let firstPane = try #require(workspace.bonsplitController.allPaneIds.first)
        let panel = try #require(workspace.newFilePreviewSurface(
            inPane: firstPane,
            filePath: fileURL.path,
            focus: true
        ))
        try #require(manager.focusedPDFFilePreviewPanel === panel)
        let pdfView = PDFView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        pdfView.document = try #require(PDFDocument(data: pdfData))
        panel.attachPDFPreview(root: pdfView, primaryResponder: pdfView)
        #expect(!manager.isFindVisible)

        #expect(manager.startSearch(), "Cmd+F must route to a focused PDF preview")
        #expect(manager.isFindVisible)
        let searchState = try #require(panel.pdfSearchState)
        searchState.needle = "NEEDLE"
        #expect(pdfView.highlightedSelections?.count == 2, "Matching must be case-insensitive")
        #expect(searchState.total == 2)
        #expect(searchState.selected == 0)

        manager.findNext()
        #expect(searchState.selected == 1)
        manager.findNext()
        #expect(searchState.selected == 0, "Find Next must wrap to the first match")
        manager.findPrevious()
        #expect(searchState.selected == 1, "Find Previous must wrap to the last match")
        #expect(pdfView.currentSelection?.string == "needle")

        manager.hideFind()
        #expect(!manager.isFindVisible)
        #expect(pdfView.highlightedSelections?.isEmpty ?? true, "Hiding find must clear match highlights")
    }

    @Test(.timeLimit(.minutes(1)))
    func reloadedDocumentReplacesStaleMatchesWithoutMovingViewport() async throws {
        let fileURL = Self.temporaryPDFURL()
        try Self.pdfData("Needle one\nplain line\nneedle two\n").write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let panel = FilePreviewPanel(workspaceId: UUID(), filePath: fileURL.path, startFileWatcher: false)
        defer { panel.close() }
        let container = FilePreviewPDFContainerView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        defer { container.close() }
        container.setPanel(panel)
        let pdfView = try #require(Mirror(reflecting: container).descendant("pdfView") as? PDFView)
        await Self.waitForNewDocument(in: pdfView) { container.setURL(fileURL, revision: 0) }
        panel.startPDFFind()
        let searchState = try #require(panel.pdfSearchState)
        searchState.needle = "needle"
        #expect(searchState.total == 2)

        try Self.pdfData("one needle left\n").write(to: fileURL)
        await Self.waitForNewDocument(in: pdfView) { container.setURL(fileURL, revision: 1) }

        let document = try #require(pdfView.document)
        #expect(searchState.total == 1, "A reload must recount matches in the new document")
        let highlights = pdfView.highlightedSelections ?? []
        #expect(highlights.count == 1)
        #expect(
            highlights.allSatisfy { $0.pages.allSatisfy { $0.document === document } },
            "Highlights must not point into the replaced document"
        )
        #expect(searchState.selected == nil, "A reload must not jump the restored viewport to a match")
    }

    @Test
    func unavailablePDFDoesNotClaimFind() throws {
        let manager = TabManager()
        let workspace = manager.addWorkspace(select: true, eagerLoadTerminal: false)
        defer { workspace.teardownAllPanels() }
        let firstPane = try #require(workspace.bonsplitController.allPaneIds.first)
        let panel = try #require(workspace.newFilePreviewSurface(
            inPane: firstPane,
            filePath: Self.temporaryPDFURL().path,
            focus: true
        ))
        try #require(panel.previewMode == .pdf && panel.isFileUnavailable)
        try #require(workspace.focusedPanelId == panel.id)

        #expect(!manager.startSearch(), "A PDF showing File unavailable has no find bar to open")
        #expect(!manager.isFindVisible)
    }

    /// Another panel's focus respects a focused text field, so leaving the PDF
    /// must release the find field or typing keeps going into the search.
    @Test
    func leavingPanelReleasesFindField() throws {
        let panel = FilePreviewPanel(workspaceId: UUID(), filePath: Self.temporaryPDFURL().path, startFileWatcher: false)
        defer { panel.close() }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 320),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        defer {
            window.orderOut(nil)
            window.close()
        }
        let pdfView = PDFView(frame: NSRect(x: 0, y: 0, width: 480, height: 280))
        let findField = FindSelectionTrackingTextField(frame: NSRect(x: 0, y: 290, width: 200, height: 24))
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 480, height: 320))
        content.addSubview(pdfView)
        content.addSubview(findField)
        window.contentView = content
        panel.attachPDFPreview(root: pdfView, primaryResponder: pdfView)
        window.makeKeyAndOrderFront(nil)
        panel.startPDFFind()
        findField.cmuxSelectionOwner = panel.pdfSearchState
        #expect(window.makeFirstResponder(findField))
        try #require(panel.isPDFFindFieldFocused)

        panel.unfocus()

        #expect(!panel.isPDFFindFieldFocused, "Leaving the PDF must release its find field")
        #expect(!panel.pdfFindCanTakeFocus, "A remounted find bar must not take focus back from another panel")
        panel.startPDFFind()
        #expect(panel.pdfFindCanTakeFocus)
    }

    private static func pdfData(_ text: String) -> Data {
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        textView.string = text
        return textView.dataWithPDF(inside: textView.bounds)
    }

    private static func temporaryPDFURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("pdf")
    }

    /// Runs `action` and returns once the PDF view shows a different, non-nil document.
    private static func waitForNewDocument(in pdfView: PDFView, perform action: () -> Void) async {
        let previous = pdfView.document
        let changes = NotificationCenter.default.notifications(named: .PDFViewDocumentChanged, object: pdfView)
        action()
        if let document = pdfView.document, document !== previous { return }
        for await _ in changes {
            if let document = pdfView.document, document !== previous { return }
        }
    }
}
