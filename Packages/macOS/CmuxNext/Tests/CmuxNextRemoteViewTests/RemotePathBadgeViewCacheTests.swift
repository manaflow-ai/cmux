import AppKit
@testable import CmuxNextRemoteView
import Testing

@MainActor
struct RemotePathBadgeViewCacheTests {
    @Test func skipsRedundantStatusAndDotLayoutWritesUntilInputsChange() {
        let view = RemotePathBadgeView(frame: NSRect(x: 0, y: 0, width: 120, height: 22))
        var colorsA = RemotePaneColors()
        colorsA.textSecondary = NSColor(srgbRed: 0.2, green: 0.2, blue: 0.2, alpha: 1)
        colorsA.hoverFill = NSColor(srgbRed: 0.9, green: 0.9, blue: 0.9, alpha: 1)
        colorsA.success = NSColor(srgbRed: 0.1, green: 0.7, blue: 0.2, alpha: 1)

        var colorsB = colorsA
        colorsB.hoverFill = NSColor(srgbRed: 0.15, green: 0.15, blue: 0.18, alpha: 1)

        let statusA = RemoteViewStatus(path: .direct, rttMs: 4, state: .streaming)
        let statusB = RemoteViewStatus(path: .direct, rttMs: 12, state: .streaming)

        view.update(status: statusA, ended: false, colors: colorsA)
        #expect(view.updateApplyCount == 1)

        view.update(status: statusA, ended: false, colors: colorsA)
        #expect(view.updateApplyCount == 1)

        view.update(status: statusB, ended: false, colors: colorsA)
        #expect(view.updateApplyCount == 2)

        view.update(status: statusB, ended: false, colors: colorsB)
        #expect(view.updateApplyCount == 3)

        view.layout()
        #expect(view.dotLayoutCount == 1)

        view.layout()
        #expect(view.dotLayoutCount == 1)

        view.frame = NSRect(x: 0, y: 0, width: 140, height: 26)
        view.layout()
        #expect(view.dotLayoutCount == 2)
    }
}
