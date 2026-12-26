public import CoreGraphics

extension CGEvent {
    /// This event with no modifier key held. An event made with a nil source starts with the modifiers the Mac
    /// reports at that moment, so on a Mac that reports a held Command a plain Return is Command-Return and a plain
    /// wheel notch is a Command-scroll. A test's event says which keys it holds: call this, then set `flags`.
    public func withoutHeldKeys() -> CGEvent {
        flags = []
        return self
    }
}
