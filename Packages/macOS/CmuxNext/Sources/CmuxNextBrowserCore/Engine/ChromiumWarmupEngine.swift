public import CmuxNextCompat
public import Foundation

/// The Chromium engine surface ``ChromiumWarmup`` drives: availability, framework preloading,
/// initialization, memory-pressure holds, and spare-window preparation.
@MainActor
public protocol ChromiumWarmupEngine: AnyObject {
    var availability: BrowserEngineAvailability { get }
    var isRunning: Bool { get }
    var wantsPageSpareWindow: Bool { get }
    var pagesArriving: Bool { get }
    var onSpareWindowNeeded: (@MainActor () -> Void)? { get set }
    var onPagesArrived: (@MainActor () -> Void)? { get set }

    func followMemoryPressure(_ events: MemoryPressureEvents)
    func preload()
    func usedRecently(within window: TimeInterval) async -> Bool
    func libraryLoadEnded() async
    func warmStart(reason: String) async
    @discardableResult func preparePageSpareWindow() -> Bool
    @discardableResult func prepareSpareWindow() -> Bool
    func webPageLikely()
}
