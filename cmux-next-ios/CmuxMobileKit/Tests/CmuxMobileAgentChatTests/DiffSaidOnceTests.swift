import CmuxMobileDiff
import Testing

/// The Agent Edits screens say each thing once (redundant-UI audit surfaces-21, surfaces-22):
/// the file count only in the Changes list's first row, not again in the nav subtitle; a viewed
/// file collapses to its header (the Mac's way) instead of a "Tap Viewed" instruction.
@Suite struct DiffSaidOnceTests {
    private let files = [
        DiffFile(path: "Sources/A.swift", oldText: "a\n", newText: "b\n"),
        DiffFile(path: "Sources/B.swift", oldText: nil, newText: "c\n"),
        DiffFile(path: "Sources/C.swift", oldText: "d\n", newText: "e\n"),
    ]

    @Test func theFileCountIsInTheFirstRowOnly() {
        let changes = DiffChangeSet(id: "session", title: "Agent Edits", subtitle: "Edits in this chat", files: files)
        #expect(changes.filesChangedTitle == "3 files changed")
        #expect(changes.sourceLine == "Edits in this chat")
        #expect(changes.sourceLine?.contains("file") == false)
    }

    @Test func oneFileIsSingular() {
        let changes = DiffChangeSet(id: "turn-1", title: "Changes", subtitle: "This turn", files: [files[0]])
        #expect(changes.filesChangedTitle == "1 file changed")
        #expect(changes.sourceLine == "This turn")
    }

    @Test func aSourceWithNoNameShowsNoSecondLine() {
        let changes = DiffChangeSet(id: "turn-1", title: "Changes", subtitle: "", files: files)
        #expect(changes.sourceLine == nil)
    }

    @Test @MainActor func aViewedFileCollapsesToItsHeader() {
        #expect(DiffViewerState.fileBody(isViewed: true, isPrepared: true) == .collapsed)
        #expect(DiffViewerState.fileBody(isViewed: true, isPrepared: false) == .collapsed)
        #expect(DiffViewerState.fileBody(isViewed: false, isPrepared: true) == .code)
        #expect(DiffViewerState.fileBody(isViewed: false, isPrepared: false) == .preparing)
    }
}
