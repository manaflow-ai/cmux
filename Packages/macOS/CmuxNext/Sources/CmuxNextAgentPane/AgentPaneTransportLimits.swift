public import Foundation
import CmuxPagePushBound

/// Flow-control and queue bounds for ``AgentPaneTransport`` (``AgentPaneTransport/Limits``).
public nonisolated struct AgentPaneTransportLimits: Sendable {
    /// Past these, the page is a full queue behind: stream notifications are shed until it
    /// catches up, then it gets one `_acpmux/lagged` and reads what it missed
    /// (``AcpmuxPaneShedding``). Replies and requests still queue.
    public var maximumQueuedFrames = 8192
    public var maximumQueuedBytes = 32 << 20
    /// The ceiling for what still queues past the bounds above (replies, requests, observed
    /// notifications): only past it does the socket close with
    /// ``AgentPaneTransportError/inboundOverflow``. Above the daemon's largest frame (31 MiB),
    /// so one whole reply never ends a connection.
    public var ceilingQueuedFrames = 32768
    public var ceilingQueuedBytes = 128 << 20
    public var maximumFramesPerFlush = 512
    public var maximumBytesPerFlush = 4 << 20
    /// One push while the page has a key or pointer event pending or just handled (its ack's
    /// `inputPending`): small enough that the page's apply of it leaves the frame to the key.
    public var inputFramesPerFlush = 64
    public var inputBytesPerFlush = 64 << 10
    /// What a held page (one that stopped draining, ``AgentPaneTransport/pageStalled``) holds of its
    /// stream: past it, stream notifications are shed, and once the page acks again it reads what it
    /// missed after one `_acpmux/lagged`. A pane nobody can see holds none of its chat's stream
    /// (``AcpmuxPaneSocket/setHidden(_:)``).
    public var hiddenQueuedFrames = 1024
    public var hiddenQueuedBytes = 1 << 20
    /// Longest wait for a page's ack of a push (``AgentPaneTransport/acked(connection:seq:inputPending:)``)
    /// before the next push goes anyway: a page that never acks (an old page, a lost ack) is
    /// paced as before, a push per quarter second at worst, until ``maximumUnackedBytes`` or
    /// ``maximumUnackedPushes`` of pushes wait unacked.
    public var ackDeadline: Duration = .milliseconds(250)
    /// What the host pushes a page that does not ack before it stops pushing (``AgentPaneTransport/pageStalled``).
    /// A page whose main thread is stuck reads none of its pushes: each one that went on the
    /// deadline waited in its renderer, unread (Leo's NIGHTLY 9d514c685e48: a chat page spinning
    /// in a script grew its renderer to 14 GB, 11 GB of it in PartitionAlloc). Past either bound
    /// the socket holds the stream within ``hiddenQueuedBytes`` and sheds past it;
    /// the page's next ack resumes the pushes, and it reads what it missed after one `_acpmux/lagged`.
    public var maximumUnackedBytes = 8 << 20
    public var maximumUnackedPushes = 240
    public var maximumOutstandingSends = 8192
    public var connectTimeout: TimeInterval = 10
    public init() {}

    /// The unacked bounds as the push ledger reads them.
    var pushBounds: PagePushLedger.Bounds {
        PagePushLedger.Bounds(maximumUnackedBytes: maximumUnackedBytes, maximumUnackedPushes: maximumUnackedPushes)
    }

    /// The queue bounds as the socket's held stream reads them (a held page: one that stopped draining).
    var queueBounds: PageQueueBounds {
        PageQueueBounds(maximumFrames: maximumQueuedFrames, maximumBytes: maximumQueuedBytes,
                        heldFrames: hiddenQueuedFrames, heldBytes: hiddenQueuedBytes,
                        ceilingFrames: ceilingQueuedFrames, ceilingBytes: ceilingQueuedBytes)
    }
}
