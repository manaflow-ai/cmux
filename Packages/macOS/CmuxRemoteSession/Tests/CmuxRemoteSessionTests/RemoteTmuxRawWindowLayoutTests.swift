import CmuxRemoteSession
import Testing

/// The connection skips a window's rects fetch when a new layout equals the one it already
/// verified, so equality has to change whenever the pane geometry tmux reported changes.
@Suite
struct RemoteTmuxRawWindowLayoutTests {
    private func pane(_ id: Int, width: Int = 80, height: Int = 24, x: Int = 0) -> RemoteTmuxLayoutNode {
        RemoteTmuxLayoutNode(width: width, height: height, x: x, y: 0, content: .pane(id))
    }

    private func split() -> RemoteTmuxLayoutNode {
        RemoteTmuxLayoutNode(width: 80, height: 24, x: 0, y: 0, content: .horizontal([
            pane(1, width: 40), pane(2, width: 39, x: 41),
        ]))
    }

    @Test
    func sameReportedLayoutIsEqual() {
        let a = RemoteTmuxRawWindowLayout(node: split(), visibleNode: split(), zoomed: false)
        let b = RemoteTmuxRawWindowLayout(node: split(), visibleNode: split(), zoomed: false)
        #expect(a == b)
    }

    @Test
    func differentPaneGeometryIsNotEqual() {
        let a = RemoteTmuxRawWindowLayout(node: pane(1), visibleNode: pane(1), zoomed: false)
        let b = RemoteTmuxRawWindowLayout(
            node: pane(1, width: 100, height: 30), visibleNode: pane(1, width: 100, height: 30), zoomed: false
        )
        #expect(a != b)
    }

    @Test
    func zoomingAPaneIsNotEqual() {
        let unzoomed = RemoteTmuxRawWindowLayout(node: split(), visibleNode: split(), zoomed: false)
        let zoomed = RemoteTmuxRawWindowLayout(node: split(), visibleNode: pane(1), zoomed: true)
        #expect(unzoomed != zoomed)
        #expect(unzoomed != RemoteTmuxRawWindowLayout(node: split(), visibleNode: split(), zoomed: true))
    }

    @Test
    func missingVisibleTreeIsNotEqual() {
        let withVisible = RemoteTmuxRawWindowLayout(node: split(), visibleNode: split(), zoomed: false)
        let withoutVisible = RemoteTmuxRawWindowLayout(node: split(), visibleNode: nil, zoomed: false)
        #expect(withVisible != withoutVisible)
    }
}
