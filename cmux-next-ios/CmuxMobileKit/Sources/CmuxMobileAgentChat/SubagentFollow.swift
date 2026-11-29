// Outside `#if os(iOS)`: the follow rule is plain state, so its tests
// (ChatListsCoalesceTests) compile on the package's macOS build too.

/// Whether a subagent transcript follows its end, and how its size changes hold the reader.
struct SubagentFollow: Equatable {
    enum Anchor { case top, bottom }

    /// The reader is on the end (within 60 pt), by their own scroll or at rest there.
    var follows = false

    /// Where size changes anchor: the end only while following a running subagent (growth keeps
    /// the end in place in the same pass); otherwise the top, so rows measured as the reader
    /// scrolls (a finished transcript's 15,000 pt log) move nothing on screen.
    func sizeChangeAnchor(running: Bool) -> Anchor {
        follows && running ? .bottom : .top
    }

    /// A scroll geometry change; true when the view should scroll to its end (rows came in below
    /// a reader at rest on the end of a running subagent).
    mutating func changed(atEnd: Bool, grew: Bool, scrolling: Bool, running: Bool) -> Bool {
        if scrolling {
            // The reader's own scroll decides.
            follows = atEnd
            return false
        }
        if atEnd {
            follows = true
            return false
        }
        return follows && running && grew
    }
}
