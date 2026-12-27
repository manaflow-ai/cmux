// PROBE (scratch, not for merge): a timeline of the list's frames, GPU ends and drop events.
import Foundation

public enum ListTimelineProbe {
    nonisolated(unsafe) public static var log: (@Sendable (String) -> Void)?
    nonisolated(unsafe) static var autoscrolling = false
}
