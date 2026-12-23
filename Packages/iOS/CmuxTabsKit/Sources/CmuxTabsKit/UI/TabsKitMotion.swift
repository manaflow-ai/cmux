#if os(iOS)
import Foundation

/// A tab zoom is running (from its first frame to its settle): the app holds work that would land
/// in its frames for the frame after it, as it holds costly drawings while a finger is down
/// (`TabsKitTouchQuiet`).
@MainActor
public struct TabsKitMotion {
    public init() {}
    /// Each running zoom, asked whether it still runs: one that went away mid-flight (its screen
    /// closed) answers no, and holds nothing back.
    private static var running: [ObjectIdentifier: @MainActor () -> Bool] = [:]

    /// A tab zoom is on screen.
    public static var isMoving: Bool {
        running = running.filter { $0.value() }
        return !running.isEmpty
    }

    static func started(_ owner: AnyObject, runs: @escaping @MainActor () -> Bool) { running[ObjectIdentifier(owner)] = runs }
    static func stopped(_ owner: AnyObject) { running[ObjectIdentifier(owner)] = nil }
}
#endif
