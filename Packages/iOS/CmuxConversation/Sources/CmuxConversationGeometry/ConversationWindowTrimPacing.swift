/// When the loaded window is trimmed, and what waits for it.
///
/// A trim lets the far side of the window go and resets the transcript's
/// rows: about 10 ms of main thread for a window of a thousand messages. It
/// used to run on the next turn of the main thread after what asked for it,
/// a landed page or another person's message, so it shared that one's
/// display frame: a page landing (3 to 8 ms) and the trim, or a burst's
/// update and the trim, came to 17 to 23 ms in one frame, a frame late for a
/// reader paging through a long history or following a burst (the Chief
/// bench's `deep-older`, `bound-older`, `bound-newer` and `burst-follow`,
/// 2026-12-10).
///
/// So the trim takes a display frame to itself. It runs in the frame after
/// the one that asked for it; in that frame nothing else changes the
/// transcript (other people's changes and a measured page wait, the owner
/// holds them while `isTrimFrame`), and they land in the frame after it.
/// A request made during a trim's frame is for the frame after that one, so
/// trims and landings take turns.
///
/// A frame that already has other people's changes to land is theirs: the
/// trim waits for one without, at most `busyFramesWaited` frames (a burst
/// that fills every frame would keep the window growing), and then shares
/// one after all.
///
/// A page on its way is busy too. The trim builds the rows again from the
/// store, which already holds a page whose rows are still being measured
/// off the main thread, so a trim beside one measured that page's rows
/// itself, in its own frame: 13 to 18 ms where a trim alone took 9 (Chief
/// bench `deep-older`, 2026-12-10, a reader held at the top with a page
/// landing every other frame). So while a trim waits no new page is asked
/// for (`holdsPages`), the pages already asked for land first, and the trim
/// has a frame with nothing else in it. Paging goes on in the frame after.
public struct ConversationWindowTrimPacing: Sendable, Equatable {
    /// What a display frame is for.
    public enum Frame: Sendable, Equatable {
        /// Nothing of the trim's.
        case free
        /// The trim, and nothing else.
        case trim
        /// What waited for the trim's frame to end.
        case release
    }

    /// How many frames with other people's changes to land the trim lets pass first.
    public static let busyFramesWaited = 6

    /// A trim was asked for and has not had its frame yet.
    public private(set) var isRequested = false
    private var busyFramesPassed = 0
    /// The display frame now running is the trim's.
    public private(set) var isTrimFrame = false

    /// Whether the owner's display link has more to do for the trim.
    public var wantsFrame: Bool { isRequested || isTrimFrame }

    /// Whether the next page of history waits: from the request until the trim's frame is
    /// over. The owner asks for it again in the frame after (`Frame.release`).
    public var holdsPages: Bool { wantsFrame }

    public init() {}

    /// A page landed or a message arrived with the window over its size.
    public mutating func request() {
        isRequested = true
    }

    /// A display frame began; returns what it is for. `isBusy`: other people's changes wait
    /// to land in it, or a page of history is on its way.
    public mutating func beginFrame(isBusy: Bool = false) -> Frame {
        let wasTrimFrame = isTrimFrame
        isTrimFrame = false
        if wasTrimFrame { return .release }
        guard isRequested else { return .free }
        if isBusy, busyFramesPassed < Self.busyFramesWaited {
            busyFramesPassed += 1
            return .free
        }
        isRequested = false
        busyFramesPassed = 0
        isTrimFrame = true
        return .trim
    }
}
