import CoreGraphics

/// The size of a question option's choice mark (its circle or square, checked or not), in points: 20 at the
/// default text size, growing with the option's body text up to 32. A fixed 20 sat beside 53 pt body text at the
/// largest accessibility size, a dot by a wall of text (2026-12-17); unbounded it would take the label's width.
public enum ChoiceMarkSize {
    public static let standard: CGFloat = 20
    public static let largest: CGFloat = 32

    /// The mark's size for body text of `bodyPointSize` (17 at the default text size).
    public static func points(bodyPointSize: CGFloat) -> CGFloat {
        min(largest, (standard * bodyPointSize / 17).rounded())
    }
}
