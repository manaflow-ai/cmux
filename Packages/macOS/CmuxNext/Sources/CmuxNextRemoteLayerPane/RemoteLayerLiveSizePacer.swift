import AppKit
import CmuxNextWakeups
import CmuxRemoteLayerWire

/// Sends a pane's new place and size to its helper at most once a display refresh while the window is in a live
/// resize (PROTOCOL.md, "Resizing in step"). AppKit takes about two resize steps a refresh, and the helper drew each:
/// with eight panes, eight processes drawing and committing twice a refresh was what still kept an 8-pane drag at
/// 17.5% missed frames against 1.7% with the helpers stopped (2026-12-13). The screen shows one picture a refresh, so
/// the first size of each refresh goes at once and the rest of that refresh wait; the next refresh's first size
/// replaces them. A held size goes only when a whole refresh passed with no newer one (the drag paused), or when the
/// drag ends. The canvas placing covers the rest of a step's trail (the picture's top left stays at the pane's).
///
/// Outside a live resize every size goes at once: a split moved sends each size with a fence, in step with cmux's
/// frame, and holding one back would break that step.
///
/// Off unless `debug.remote_layer resize {live_pacing: true}` turns it on. Measured on a fleet Mac (2026-12-15, 8
/// helper panes, 8 rounds each, paired 95% intervals), pacing missed fewer of cmux's frames (27.3% against 32.3%) but
/// the picture matched the pane's size in fewer drag frames (59.2% against 69.5%), and trailed it by more than a frame
/// in 5.6% of them against 0.6%: the size held at a refresh took the next refresh's at-once slot, so in a steady drag
/// each size reached the helper a refresh late. The panes' picture quality comes first. A held size now waits for a
/// refresh with nothing newer instead, so each refresh's first size goes at once.
@MainActor
final class RemoteLayerLiveSizePacer {
    typealias Geometry = RemoteLayerMessage.Geometry

    /// true: in a live resize at most one size a refresh goes (above); false, the default: every size goes at once,
    /// as outside one. `debug.remote_layer` compares the two.
    var pacesLiveResize = false {
        didSet { if !pacesLiveResize { flush() } }
    }
    /// The newest geometry held for the next refresh.
    private(set) var held: Geometry?
    /// A geometry went since the last display refresh: a newer one waits for the next.
    private(set) var sentSinceRefresh = false
    /// The held geometry already waited through one refresh: the drag paused, so it goes at the next one.
    private var heldThroughRefresh = false
    /// Geometries sent, and geometries held that a newer one replaced before they went (`remoteLayer.state`).
    private(set) var sent = 0
    private(set) var skipped = 0

    private let inLiveResize: @MainActor () -> Bool
    private let send: @MainActor (Geometry) -> Void
    /// The pane's view: the held geometry goes on its window's refreshes.
    private weak var view: NSView?
    private lazy var frames = FrameClient(owner: "remoteLayer.size", isAnimation: false, scheduler: { [weak self] in
        self?.view.map(FrameScheduler.forView) ?? .app
    }) { [weak self] _ in self?.refreshed() ?? false }

    /// `inLiveResize`: the view's window is in a live resize (``NSView/inLiveResize``, the default). `send` sends one
    /// geometry to the helper.
    init(view: NSView, inLiveResize: (@MainActor () -> Bool)? = nil, send: @escaping @MainActor (Geometry) -> Void) {
        self.view = view
        self.inLiveResize = inLiveResize ?? { [weak view] in view?.inLiveResize ?? false }
        self.send = send
    }

    /// The pane's place or size changed to `geometry`: sent now, or, in a live resize with one sent since the last
    /// refresh, held for the next refresh (a newer one replaces it).
    func offer(_ geometry: Geometry) {
        guard pacesLiveResize, inLiveResize() else {
            held = nil
            return go(geometry)
        }
        frames.activate()
        if held != nil { skipped += 1 }
        heldThroughRefresh = false
        if sentSinceRefresh {
            held = geometry
            return
        }
        held = nil
        sentSinceRefresh = true
        go(geometry)
    }

    /// A display refresh: the next size goes at once. A held geometry goes only once it has waited through a whole
    /// refresh with no newer size (the drag paused): while the drag moves, the next step's size replaces it at once.
    /// Sending it at the refresh used up the refresh's one at-once size, so in a steady drag every size reached the
    /// helper a refresh after the pane took it (2026-12-15 on cmux21: in step 59% of moving frames against 70%
    /// unpaced, 22% of them half to one frame behind). True keeps the refreshes coming while one is held.
    func refreshed() -> Bool {
        sentSinceRefresh = false
        guard let geometry = held else { return false }
        guard heldThroughRefresh else {
            heldThroughRefresh = true
            return true
        }
        held = nil
        heldThroughRefresh = false
        sentSinceRefresh = true
        go(geometry)
        return true
    }

    /// The live resize ended (or pacing was turned off): a held geometry goes now, not at the next refresh.
    func flush() {
        heldThroughRefresh = false
        guard let geometry = held else { return }
        held = nil
        go(geometry)
    }

    /// The helper was just sent the pane's current geometry another way (`hello`): a held one is older and never goes.
    func discard() {
        held = nil
        heldThroughRefresh = false
    }

    private func go(_ geometry: Geometry) {
        sent += 1
        send(geometry)
    }
}
