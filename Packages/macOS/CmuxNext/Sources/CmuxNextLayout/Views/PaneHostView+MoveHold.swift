import AppKit
import CmuxNextDesign

/// MOVE HOLD. A split shows in one frame, and from that frame each pane's layer moves from its old rect to its new
/// one (`PaneCommitMotion`). Content that is the picture of a page (``PaneCommitMotionPicture``) asks its host to hold
/// it while its pane gets smaller:
///
/// - From the ask to the release the content keeps the size it had, at the clip's top-left corner (the corner the
///   pane's layer keeps while it moves). The host and its clip take their new frames as each pane does, so the
///   content is larger than both. The clip's layer gets the pane's change of size as a move
///   (``PaneCommitMotion/moveClip(of:_:)``): it cuts the content at the pane's inset and with the pane's corners in
///   each frame, from the old rect to the new one. The old picture is whole under the edge that moves, and the end
///   of the move changes no edge.
/// - The release (the frame that ends the move) gives the content its pane's size, one time. The content hears that
///   size before it takes it and that it rests after it (`PaneMotionTargeting`, `PaneMotionSettling`: a page shows
///   its frame at that size in the same commit when it comes in time).
/// - A second change before the release keeps the hold. A pane that has the held size again at the release resizes
///   nothing. A pane that a second change makes larger than the held size ends the hold in that change's frame
///   (`PaneClipView.setFrameSize`).
/// - A resize key before the release begins the key's hold with the held picture. That hold keeps the same corner,
///   so the release moves nothing and gives no size: the one size comes after the key's landing.
extension PaneHostView: PaneCommitMotionContentHost {
    /// The held content's frame in the clip; nil with no hold.
    var moveContentFrame: CGRect? { clipView.moveHeldSize.map { CGRect(origin: clipView.bounds.origin, size: $0) } }

    /// Whether this host keeps its content at an old size now. A host can refuse a hold that its content asks for
    /// (``holdPaneContentForMove()``), so an unzoom asks here whether its pane has its old picture, not the motion.
    var holdsContentForMove: Bool { clipView.moveHeldSize != nil }

    func holdPaneContentForMove() {
        // A key resize's hold and a layout spring place the content themselves.
        guard clipView.moveHeldSize == nil, !awaitsOwnLanding else { return }
        let now = content.frame.size
        guard now.width >= 1, now.height >= 1 else { return }
        clipView.moveHeldSize = now
    }

    func releasePaneContentAfterMove() {
        guard let held = clipView.moveHeldSize else { return }
        clipView.moveHeldSize = nil
        // A pane that a close took out takes no size: it goes with the picture it had. A pane that a zoom covers
        // comes back with the unzoom, so it takes its size here, in the frame that hides it.
        guard let screen = superview as? ScreenContentView, !screen.context.isClosing(pane) else { return }
        // A resize key in the move began the key's hold with this picture: that hold keeps it at the same corner and
        // gives the one size after the key's landing. The content only takes that hold's frame here.
        guard !holdsUntilAfterLanding else { return layOutLetGoContent() }
        let rest = clipView.bounds.size
        guard rest != held else { return }
        content.notifyPaneMotionWillRest(sizeChange: CGSize(width: rest.width - held.width, height: rest.height - held.height))
        layOutLetGoContent()
        content.notifyPaneMotionSettled()
    }
}

extension PaneCommitMotion {
    /// The inner clip of a pane gets the change of size of the pane's move when the pane's own edge would cut its content
    /// in the wrong place. Its frame is the pane's less a constant inset, so its edge goes with the pane's edge.
    ///
    /// - A pane whose content is held: the content is larger than the clip, which cuts it at each frame's size.
    /// - A pane that grows (a zoom's pane, a close's neighbour, a split's new pane) in a style that insets its clip
    ///   (`borders`, `cards`) or rounds it (a whole card, or content that leaves its rounding to the clip): its content
    ///   has its final size from the first frame, and the clip at its final frame is larger than the pane's moving rect,
    ///   so only the pane's square edge cut the content, a padding past the outline that the ring draws there (the
    ///   outline and the dim's hole go with the clip's rect). The content's edge and the outline now go together. Content
    ///   that rounds itself (`PaneContentChrome`) keeps its corners at its final rect.
    /// - A pane that gets smaller has content at its new size already inside the clip: no move, but for a clip that
    ///   still moves from an act before (a second key in a zoom's move), which goes on with the pane's edge.
    ///
    /// The clip gets the pane's whole change of size, as each layer of the outline does, so it is the pane's rect less
    /// the padding in every frame. A split's new pane starts with no room, narrower than its padding on both sides: its
    /// clip and its outline show nothing until the pane has that room (``hideUntilItHasRoom(_:_:size:)``). The clip lost
    /// no more than its own width while the outline lost the pane's, so for the first half of the opening the content
    /// showed to the pane's square edge, a padding past the outline (Aziz, 2026-12-02: "we need to make it lines up
    /// the whole time").
    ///
    /// An unzoom's pane that shows its last frame (`showsOldPicture`) has that picture at its old size inside the clip:
    /// the clip cuts it as it cuts held content, with the pane's edge, its padding and its corners, not the host's square
    /// edge (issue 72952, item 3). Content that rounds itself has the clip's moving corners rounded too
    /// (``roundMovingClip(of:_:)``): its own rounded corners are at its rest rect, past the moving edge, so the square
    /// clip cut it with wedges past the outline's rounded corners (issue 72952, item 1).
    func moveClip(of change: Change, _ token: MotionSpring, showsOldPicture: Bool = false) {
        let host = change.host
        guard change.size != .zero, let clip = host.clipView.layer else { return }
        let held = holds[ObjectIdentifier(host)] != nil || showsOldPicture
        let grows = change.size.width <= 0 && change.size.height <= 0
        let moving = moved.contains { $0.layer === clip }
        let rounds = clip.cornerRadius > 0 || host.contentRoundsItselfWith > 0
        guard held || moving || (grows && (host.clipView.frame != host.bounds || rounds)) else { return }
        move(clip, token, origin: .zero, size: change.size)
        roundMovingClip(of: change, token)
    }

    /// The end of one hold. The holder hears it, and a page's view passes it to the host that it is in. That view
    /// can be out of its pane by now (its tab closed, or another pane took it), so the host that began the hold is
    /// told here too: no host keeps its content at an old size after the motion's end. A host with no hold does nothing.
    func endHold(_ holder: any PaneCommitMotionHolding, of host: PaneHostView) {
        holder.endPaneCommitMotionHold()
        host.releasePaneContentAfterMove()
    }
}
