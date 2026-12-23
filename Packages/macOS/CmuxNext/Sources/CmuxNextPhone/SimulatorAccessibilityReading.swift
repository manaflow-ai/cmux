/// Reads a booted iOS simulator's accessibility tree. ``SimulatorKitHID`` is the real one (CoreSimulator's
/// accessibility bridge, ``SimulatorAccessibilityBridge``); tests pass a fake.
public protocol SimulatorAccessibilityReading: Sendable {
    /// Whether the bridge loaded on this Mac; without it the simulator offers no tree.
    var isAccessibilityAvailable: Bool { get }
    /// The frontmost app's tree, frames in device points (the space taps use).
    func accessibilityTree(of udid: String) async throws -> PhoneElement
    /// The element at `point` (device points), without its children; nil when nothing is there.
    func accessibilityElement(at point: PhonePoint, of udid: String) async throws -> PhoneElement?
}
