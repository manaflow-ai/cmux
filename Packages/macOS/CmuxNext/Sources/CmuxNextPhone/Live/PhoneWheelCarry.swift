import CoreGraphics

/// Phase-less scrolling (a mouse wheel) as swipes on the phone, in shares of its screen. A smooth mouse
/// sends steps of a few points; each alone would be a swipe so short iOS takes it as a tap (ten 3 pt steps
/// opened a Settings row), so steps add up until they make a swipe at least `shortest` long.
struct PhoneWheelCarry {
    /// The shortest swipe sent, as a share of the screen.
    static let shortest: CGFloat = 0.03
    private var pending = CGPoint.zero

    /// Adds one scroll step; returns the swipe to send once the steps add up to one, else nil.
    mutating func add(_ step: CGPoint) -> CGPoint? {
        pending = CGPoint(x: pending.x + step.x, y: pending.y + step.y)
        guard hypot(pending.x, pending.y) >= Self.shortest else { return nil }
        defer { pending = .zero }
        return pending
    }
}
