import AppKit
@testable import CmuxNextRemoteLayerPane
import CmuxRemoteLayerWire
import Testing

/// With pacing on (`debug.remote_layer resize {live_pacing: true}`), a pane's sizes in a live resize of the window go
/// to its helper at most once a display refresh: AppKit takes about two resize steps a refresh, and with eight panes
/// the helpers drawing every one of them kept an 8-pane drag at 17.5% missed frames against 1.7% with them stopped
/// (2026-12-13). It is off by default: it cost the picture's step with the pane (2026-12-15). Each refresh's first size
/// goes at once; a held one goes only after a refresh with nothing newer, or when the drag ends.
@MainActor @Suite(.serialized)
struct RemoteLayerLiveSizePacerTests {
    /// Off by default: in a live resize every size goes at once, as outside one, so the picture keeps the pane's size.
    @Test func aPaneSendsEverySizeOfALiveResizeAtOnceUnlessPacingIsOn() {
        let sent = Sent()
        let pacer = RemoteLayerLiveSizePacer(view: NSView(), inLiveResize: { true }) { sent.widths.append($0.width) }
        #expect(!pacer.pacesLiveResize)
        for width in 1...5 { pacer.offer(size(width)) }
        #expect(sent.widths == [1, 2, 3, 4, 5])
        #expect(pacer.held == nil)
        #expect(pacer.skipped == 0)
        #expect(!pacer.refreshed())
    }

    @Test func outsideALiveResizeEverySizeGoesAtOnce() {
        let sent = Sent()
        let pacer = RemoteLayerLiveSizePacer(view: NSView(), inLiveResize: { false }) { sent.widths.append($0.width) }
        for width in 1...5 { pacer.offer(size(width)) }
        #expect(sent.widths == [1, 2, 3, 4, 5])
        #expect(pacer.held == nil)
        #expect(!pacer.refreshed())
        #expect(pacer.sent == 5)
    }

    @Test func inALiveResizeTheFirstSizeOfARefreshGoesAtOnceAndTheNextRefreshsFirstReplacesTheRest() {
        let sent = Sent()
        let pacer = paced(RemoteLayerLiveSizePacer(view: NSView(), inLiveResize: { true }) { sent.widths.append($0.width) })
        pacer.offer(size(1))
        #expect(sent.widths == [1])
        pacer.offer(size(2))
        pacer.offer(size(3))
        #expect(sent.widths == [1])  // held
        #expect(pacer.held?.width == 3)
        #expect(pacer.skipped == 1)  // 2 never went: 3 replaced it
        #expect(pacer.refreshed())  // 3 waits a refresh: the drag's next step may come
        #expect(sent.widths == [1])
        pacer.offer(size(4))  // the next refresh's first step: at once, and 3 is stale
        #expect(sent.widths == [1, 4])
        #expect(pacer.held == nil)
        #expect(pacer.skipped == 2)
    }

    /// Two resize steps a refresh, as AppKit takes them: each refresh's first step reaches the helper at once (never a
    /// refresh late), one a refresh, and the drag's last size when it ends.
    @Test func aLongDragSendsEachRefreshsFirstSizeAtOnceAndItsLastSizeWhenItEnds() {
        let sent = Sent()
        let window = StandInLiveResize()
        let pacer = paced(RemoteLayerLiveSizePacer(view: NSView(), inLiveResize: { window.live }) { sent.widths.append($0.width) })
        var width = 0
        for _ in 0..<60 {
            width += 1
            pacer.offer(size(width))
            #expect(sent.widths.last == Double(width))  // at once
            width += 1
            pacer.offer(size(width))
            #expect(pacer.refreshed())
        }
        #expect(sent.widths.count == 60)
        #expect(sent.widths.allSatisfy { Int($0) % 2 == 1 })
        #expect(pacer.held?.width == Double(width))
        window.live = false
        pacer.flush()  // the person let go: the last size goes now, not at the next refresh
        #expect(sent.widths.last == Double(width))
        #expect(sent.widths.count == 61)
        #expect(!pacer.refreshed())  // nothing held: the refreshes stop
        #expect(!pacer.refreshed())
    }

    /// The drag paused with a size held: it goes once a whole refresh passed with no newer size.
    @Test func aHeldSizeGoesAfterARefreshWithNoNewerOne() {
        let sent = Sent()
        let pacer = paced(RemoteLayerLiveSizePacer(view: NSView(), inLiveResize: { true }) { sent.widths.append($0.width) })
        pacer.offer(size(1))
        pacer.offer(size(2))  // held
        #expect(pacer.refreshed())
        #expect(sent.widths == [1])
        #expect(pacer.refreshed())  // a whole refresh with nothing newer: 2 goes
        #expect(sent.widths == [1, 2])
        #expect(pacer.held == nil)
        pacer.offer(size(3))  // that refresh sent one: 3 waits
        #expect(sent.widths == [1, 2])
        #expect(pacer.held?.width == 3)
    }

    @Test func aRefreshWithNothingHeldLetsTheNextSizeGoAtOnce() {
        let sent = Sent()
        let pacer = paced(RemoteLayerLiveSizePacer(view: NSView(), inLiveResize: { true }) { sent.widths.append($0.width) })
        pacer.offer(size(1))
        #expect(!pacer.refreshed())  // nothing held: the client idles
        pacer.offer(size(2))
        #expect(sent.widths == [1, 2])
    }

    @Test func aSizeAfterTheLiveResizeGoesAtOnceAndReplacesAHeldOne() {
        let sent = Sent()
        let window = StandInLiveResize()
        let pacer = paced(RemoteLayerLiveSizePacer(view: NSView(), inLiveResize: { window.live }) { sent.widths.append($0.width) })
        pacer.offer(size(1))
        pacer.offer(size(2))  // held
        window.live = false
        pacer.offer(size(3))  // a split moved, say: at once, and the held size is stale
        #expect(sent.widths == [1, 3])
        #expect(!pacer.refreshed())
        #expect(sent.widths == [1, 3])
    }

    /// The helper's `hello` carries the pane's current geometry: a size held from before it is older, and sending it
    /// (at the refresh, or when the drag ends) would leave the helper at a stale size.
    @Test func aHeldSizeOlderThanTheHelloNeverGoes() {
        let sent = Sent()
        let pacer = paced(RemoteLayerLiveSizePacer(view: NSView(), inLiveResize: { true }) { sent.widths.append($0.width) })
        pacer.offer(size(1))
        pacer.offer(size(2))  // held
        pacer.discard()  // hello sent the pane's size, 2 or newer
        #expect(!pacer.refreshed())
        pacer.flush()
        #expect(sent.widths == [1])
    }

    @Test func theDebugSwitchSendsEverySizeAtOnceAndLetsAHeldOneGo() {
        let sent = Sent()
        let pacer = paced(RemoteLayerLiveSizePacer(view: NSView(), inLiveResize: { true }) { sent.widths.append($0.width) })
        pacer.offer(size(1))
        pacer.offer(size(2))
        #expect(sent.widths == [1])
        pacer.pacesLiveResize = false
        #expect(sent.widths == [1, 2])
        pacer.offer(size(3))
        pacer.offer(size(4))
        #expect(sent.widths == [1, 2, 3, 4])
    }

    private func paced(_ pacer: RemoteLayerLiveSizePacer) -> RemoteLayerLiveSizePacer {
        pacer.pacesLiveResize = true
        return pacer
    }

    private func size(_ width: Int) -> RemoteLayerMessage.Geometry {
        .init(width: Double(width), height: 300, screenX: 10, screenY: 20, scale: 2)
    }
}

@MainActor
private final class Sent {
    var widths: [Double] = []
}

/// Whether a stand-in window is in a live resize.
@MainActor
private final class StandInLiveResize {
    var live = true
}
