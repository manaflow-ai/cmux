#if os(macOS)
import AppKit
import CmuxMetalTranscriptCore

/// Where the pointer is, for a host with cards of its own for what the transcript names (``TranscriptViewport/anchor(at:)``). Points
/// are the transcript's, from the view's top left corner.
public enum TranscriptPointer: Equatable, Sendable {
    case moved(CGPoint)
    /// Off the transcript, or onto what stands over it: a comment's mark, or what shows through one of the view's openings.
    case left(CGPoint)
    case pressed(CGPoint)
    /// The reader's wheel or trackpad moved what is under it.
    case scrolled
}

extension MetalTranscriptNSView {
    /// The pointer moved to `point`.
    func tellPointer(_ point: CGPoint) {
        guard let onPointer else { return }
        let place = inView(point)
        let isOn = surface.notes.hovered == nil && !openings.contains { $0.path().contains(place) }
        onPointer(isOn ? .moved(point) : .left(point))
    }
}
#endif
