import AppKit
import Combine
import PDFKit
import SwiftUI

struct FilePreviewPDFView: NSViewRepresentable {
    let panel: FilePreviewPanel
    let revision: Int
    let isVisibleInUI: Bool
    let backgroundColor: NSColor
    let drawsBackground: Bool

    func makeNSView(context: Context) -> FilePreviewPDFContainerView {
        panel.nativeViewSessions.pdf.view(
            panel: panel,
            revision: revision,
            isVisibleInUI: isVisibleInUI,
            backgroundColor: backgroundColor,
            drawsBackground: drawsBackground
        )
    }

    func updateNSView(_ nsView: FilePreviewPDFContainerView, context: Context) {
        panel.nativeViewSessions.pdf.update(
            nsView,
            panel: panel,
            revision: revision,
            isVisibleInUI: isVisibleInUI,
            backgroundColor: backgroundColor,
            drawsBackground: drawsBackground
        )
    }

    /// Layers the panel's find bar over the PDF while find is active.
    func withPDFFindBar() -> some View {
        overlay {
            if let searchState = panel.pdfSearchState {
                BrowserSearchOverlay(
                    panelId: panel.id,
                    searchState: searchState,
                    focusRequestGeneration: 0,
                    canApplyFocusRequest: { _ in panel.pdfSearchState != nil && panel.pdfFindCanTakeFocus },
                    onNext: { panel.findNextPDFMatch() },
                    onPrevious: { panel.findPreviousPDFMatch() },
                    onClose: { panel.hidePDFFind() },
                    onFieldDidFocus: {}
                )
                // Keeps the bar below the PDF's floating zoom chrome.
                .padding(.top, 50)
            }
        }
    }
}

// MARK: - Find in the PDF preview

extension FilePreviewPanel {
    private var pdfFindView: PDFView? {
        focusCoordinator.endpoint(for: .pdfCanvas) as? PDFView
    }

    /// Whether the PDF find bar's search field currently has keyboard focus.
    var isPDFFindFieldFocused: Bool {
        guard let pdfSearchState, let window = pdfFindView?.window else { return false }
        return cmuxFindTextFieldOwner(for: window.firstResponder)?.cmuxSelectionOwner === pdfSearchState
    }

    var canUsePDFSelectionForFind: Bool {
        !(pdfFindView?.currentSelection?.string ?? "").isEmpty
    }

    /// Shows the find bar, prefilled from the PDF selection when freshly opened,
    /// and focuses its search field.
    func startPDFFind() {
        pdfFindCanTakeFocus = true
        let created = pdfSearchState == nil
        if created {
            let state = BrowserSearchState(needle: pdfFindView?.currentSelection?.string ?? "")
            pdfSearchState = state
            pdfSearchNeedleCancellable = state.$needle
                .removeDuplicates()
                .map { needle -> AnyPublisher<String, Never> in
                    // 1-2 character needles match too much mid-word, so they wait for a typing pause.
                    if needle.isEmpty || needle.count >= 3 {
                        return Just(needle).eraseToAnyPublisher()
                    }
                    return Just(needle)
                        .delay(for: .milliseconds(300), scheduler: DispatchQueue.main)
                        .eraseToAnyPublisher()
                }
                .switchToLatest()
                .sink { [weak self] needle in self?.searchPDF(needle) }
        }
        let selectAll = created && !(pdfSearchState?.needle.isEmpty ?? true)
        postPDFFindFocus(selectAll: selectAll)
        // The overlay mounts after this runloop turn and can miss the first request.
        DispatchQueue.main.async { [weak self] in self?.postPDFFindFocus(selectAll: selectAll) }
    }

    func findNextPDFMatch() {
        selectPDFMatch(at: pdfSearchState?.selected.map { Int($0) + 1 } ?? 0)
    }

    func findPreviousPDFMatch() {
        selectPDFMatch(at: pdfSearchState?.selected.map { Int($0) - 1 } ?? -1)
    }

    /// Opens the find bar searching for the current PDF selection.
    func usePDFSelectionForFind() {
        guard let selection = pdfFindView?.currentSelection?.string, !selection.isEmpty else { return }
        startPDFFind()
        pdfSearchState?.needle = selection
    }

    /// Hides the find bar and clears match highlights. Focus returns to the
    /// PDF when the search field owned it.
    func hidePDFFind() {
        guard pdfSearchState != nil else { return }
        let refocusPDF = isPDFFindFieldFocused
        pdfSearchState = nil
        pdfSearchNeedleCancellable = nil
        guard let pdfView = pdfFindView else { return }
        pdfView.highlightedSelections = nil
        if refocusPDF {
            pdfView.window?.makeFirstResponder(pdfView)
        }
    }

    /// Releases a focused find field, which other panels won't take focus
    /// from, and keeps a remounted bar from reclaiming focus until the next ⌘F.
    func unfocusPDFFind() {
        pdfFindCanTakeFocus = false
        if isPDFFindFieldFocused { pdfFindView?.window?.makeFirstResponder(nil) }
    }

    private func postPDFFindFocus(selectAll: Bool) {
        guard pdfSearchState != nil else { return }
        NotificationCenter.default.post(
            name: .browserSearchFocus,
            object: id,
            userInfo: [FindFocusNotificationKey.selectAll: selectAll]
        )
    }

    private func searchPDF(_ needle: String) {
        highlightPDFMatches(needle)
        selectPDFMatch(at: 0)
    }

    /// Re-runs the open query against a newly loaded document without moving
    /// its viewport. PDFView otherwise keeps the old document's highlights.
    func refreshPDFFindMatches() {
        if let needle = pdfSearchState?.needle { highlightPDFMatches(needle) }
    }

    // ponytail: synchronous whole-document search on the main actor. On a dense 500-page PDF the first
    // search of a loaded document takes ~1 s (~45 ms after), and a 1-character needle ~1.2 s cold.
    // Upgrade path: PDFDocument.beginFindString with incremental results.
    private func highlightPDFMatches(_ needle: String) {
        guard let pdfView = pdfFindView else { return }
        let matches = needle.isEmpty ? [] : pdfView.document?.findString(needle, withOptions: .caseInsensitive) ?? []
        matches.forEach { $0.color = .findHighlightColor }
        pdfView.highlightedSelections = matches
        pdfSearchState?.total = needle.isEmpty ? nil : UInt(matches.count)
        pdfSearchState?.selected = nil
    }

    /// Selects and scrolls to the match at `index`, wrapping around both ends.
    private func selectPDFMatch(at index: Int) {
        guard let pdfView = pdfFindView,
              let matches = pdfView.highlightedSelections,
              !matches.isEmpty else { return }
        let wrapped = (index % matches.count + matches.count) % matches.count
        pdfSearchState?.selected = UInt(wrapped)
        pdfView.setCurrentSelection(matches[wrapped], animate: true)
        pdfView.go(to: matches[wrapped])
    }
}
