import CmuxRemoteSession
import Testing

/// How many terminal rows a line of pane text can take, which find-window uses to tell
/// whether a match is older than the rows the attach seed painted.
@Suite struct RemoteTmuxPaneTextTests {
    @Test func aLineTakesTheRowsItWrapsOnto() {
        let text = RemoteTmuxPaneText(lines: [], paneWidth: 10, isTruncated: false)
        #expect(text.maximumRows(of: "") == 1)
        #expect(text.maximumRows(of: String(repeating: "a", count: 10)) == 1)
        #expect(text.maximumRows(of: String(repeating: "a", count: 11)) == 2)
    }

    @Test func aCharacterOutsideASCIICountsAsTwoColumns() {
        let text = RemoteTmuxPaneText(lines: [], paneWidth: 10, isTruncated: false)
        // Five wide characters fill ten columns; a sixth wraps.
        #expect(text.maximumRows(of: "漢字漢字漢") == 1)
        #expect(text.maximumRows(of: "漢字漢字漢字") == 2)
        // A combining mark is its own scalar, so it never counts under the rows tmux used.
        #expect(text.maximumRows(of: "e\u{301}") == 1)
    }

    @Test func aPaneWidthBelowOneIsStoredAsOne() {
        let text = RemoteTmuxPaneText(lines: ["ab"], paneWidth: 0, isTruncated: true)
        #expect(text.paneWidth == 1)
        #expect(text.maximumRows(of: "ab") == 2)
    }
}
