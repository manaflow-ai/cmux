public import Foundation

/// A hosted page view as App Health observes and repairs it, decoupling `CmuxNextAppHealth` from `CmuxNextPages`.
@MainActor
public protocol PageHealthTarget: AnyObject {
    var healthPartID: String { get }
    var healthInstanceID: UInt64 { get }
    var healthResource: String { get }
    var healthDescriptorID: String { get }
    var healthLabel: String { get }
    var isShownForHealth: Bool { get }
    var reloadsAfterCrash: Bool { get }
    var holdsEdits: Bool { get }
    var healthTabKey: @MainActor () -> String? { get }
    func followHealthSight(owner: AnyObject, onChange: @escaping @MainActor () -> Void)
    func probe(within wait: Duration) async -> Bool
    @discardableResult func reloadKeepingState(saveWait: Duration) async -> Bool
    @discardableResult func restartRenderer() -> Bool
    func injectHealthHang() async -> Bool
}

public extension PageHealthTarget {
    func probe() async -> Bool { await probe(within: .milliseconds(1500)) }
    @discardableResult func reloadKeepingState() async -> Bool { await reloadKeepingState(saveWait: .milliseconds(500)) }
}

/// App health's page half on the host (the shared health contract, part kind `page`): the page view
/// reports what it sees, and the App's feed turns it into the Rust health model's signals.
@MainActor
public protocol PageHealthFeed: AnyObject {
    func pageBeat(_ page: any PageHealthTarget, handled: UInt64, resting: Bool)
    var takesRestBeats: Bool { get }
    func pageInput(_ page: any PageHealthTarget)
    func pageVisibilityChanged(_ page: any PageHealthTarget)
    func pageNavigationStarted(_ page: any PageHealthTarget)
    func pageLoaded(_ page: any PageHealthTarget)
    func pageLoadFailed(_ page: any PageHealthTarget)
    func pageCrashed(_ page: any PageHealthTarget)
    func pageBusy(_ page: any PageHealthTarget)
    func pageRenderer(_ page: any PageHealthTarget, unresponsive: Bool)
    func pageClosed(_ page: any PageHealthTarget)
}
