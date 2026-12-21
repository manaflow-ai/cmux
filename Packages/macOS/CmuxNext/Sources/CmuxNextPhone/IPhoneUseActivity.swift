public import Foundation

/// An agent acting on a phone now, for the tab's banner, its touch ripple and the menu bar.
public struct IPhoneUseActivity: Sendable, Hashable {
    public var agent: IPhoneUseAgent
    public var phoneName: String
    /// When the last agent action on the phone ran.
    public var lastAction: Date
    /// The last point an agent touched, in device points (the ripple).
    public var lastTouch: PhonePoint?
    /// Bumped on every agent touch, so a view draws one ripple per touch.
    public var touchCount: Int
}
