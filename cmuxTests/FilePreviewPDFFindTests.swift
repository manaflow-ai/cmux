import AppKit
import PDFKit
import Testing

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

/// Coverage for find in the PDF file preview: the app-level find dispatch must
/// reach a focused FilePreviewPanel in PDF mode, highlight every match, and
/// step through them with wrap-around.
@MainActor
@Suite("File preview PDF find", .serialized)
struct FilePreviewPDFFindTests {
    @Test
    func findRoutesToFocusedPDFPreviewAndWrapsThroughMatches() throws {
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        textView.string = "Needle one\nplain line\nneedle two\n"
        let pdfData = textView.dataWithPDF(inside: textView.bounds)
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("pdf")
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
}
