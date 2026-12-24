public import CmuxNextWakeups
public import Foundation

/// The Chromium engine surface driven by ``ChromiumWarmup``, decoupled from `CmuxNextBrowser`.
@MainActor
public struct ChromiumWarmupEngine {
    public var isAvailable: @MainActor () -> Bool
    public var isRunning: @MainActor () -> Bool
    public var preload: @MainActor () -> Void
    public var usedRecently: @MainActor (TimeInterval) async -> Bool
    public var libraryLoadEnded: @MainActor () async -> Void
    public var warmStart: @MainActor (String) async -> Void
    public var wantsPageSpareWindow: @MainActor () -> Bool
    public var pagesArriving: @MainActor () -> Bool
    public var preparePageSpareWindow: @MainActor () -> Bool
    public var prepareSpareWindow: @MainActor () -> Void
    public var webPageLikely: @MainActor () -> Void
    public var setSpareWindowNeeded: @MainActor (@escaping @MainActor () -> Void) -> Void
    public var setPagesArrived: @MainActor (@escaping @MainActor () -> Void) -> Void
    public var followMemoryPressure: @MainActor (MemoryPressureEvents) -> Void

    public static func defaultUsedRecently(_: TimeInterval) async -> Bool { false }
    public static func defaultLibraryLoadEnded() async {}
    public static func defaultWarmStart(_: String) async {}

    public static let unavailable = ChromiumWarmupEngine()

    public init(
        isAvailable: @escaping @MainActor () -> Bool = { false },
        isRunning: @escaping @MainActor () -> Bool = { false },
        preload: @escaping @MainActor () -> Void = {},
        usedRecently: @escaping @MainActor (TimeInterval) async -> Bool = ChromiumWarmupEngine.defaultUsedRecently,
        libraryLoadEnded: @escaping @MainActor () async -> Void = ChromiumWarmupEngine.defaultLibraryLoadEnded,
        warmStart: @escaping @MainActor (String) async -> Void = ChromiumWarmupEngine.defaultWarmStart,
        wantsPageSpareWindow: @escaping @MainActor () -> Bool = { false },
        pagesArriving: @escaping @MainActor () -> Bool = { false },
        preparePageSpareWindow: @escaping @MainActor () -> Bool = { false },
        prepareSpareWindow: @escaping @MainActor () -> Void = {},
        webPageLikely: @escaping @MainActor () -> Void = {},
        setSpareWindowNeeded: @escaping @MainActor (@escaping @MainActor () -> Void) -> Void = { _ in },
        setPagesArrived: @escaping @MainActor (@escaping @MainActor () -> Void) -> Void = { _ in },
        followMemoryPressure: @escaping @MainActor (MemoryPressureEvents) -> Void = { _ in }
    ) {
        self.isAvailable = isAvailable
        self.isRunning = isRunning
        self.preload = preload
        self.usedRecently = usedRecently
        self.libraryLoadEnded = libraryLoadEnded
        self.warmStart = warmStart
        self.wantsPageSpareWindow = wantsPageSpareWindow
        self.pagesArriving = pagesArriving
        self.preparePageSpareWindow = preparePageSpareWindow
        self.prepareSpareWindow = prepareSpareWindow
        self.webPageLikely = webPageLikely
        self.setSpareWindowNeeded = setSpareWindowNeeded
        self.setPagesArrived = setPagesArrived
        self.followMemoryPressure = followMemoryPressure
    }
}
