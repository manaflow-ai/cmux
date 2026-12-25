public import AppKit
public import Foundation

/// What the omnibar's egress switch shows for a Cloud browser tab (https://github.com/manaflow-ai/cmux/issues/76303):
/// where the page on screen loads from, and the choice that decides it. The App computes it per page; a tab that
/// is not a Cloud browser's has none, and the switch hides.
public nonisolated struct BrowserEgressSwitch: Equatable, Sendable {
    /// The machine's choice. `automatic`: localhost from the Cloud machine, every other site from this Mac.
    public enum Choice: String, Equatable, Sendable, CaseIterable {
        case automatic, cloud, local
    }

    public var choice: Choice
    /// Whether the page on screen loads from the Cloud machine (else from this Mac).
    public var leavesFromCloud: Bool
    /// The Cloud machine's name, as its tab badge names it.
    public var machineName: String
    /// A Cloud machine draws the cloud; an SSH host is a computer like this Mac (cmux#76980).
    public var machineIsCloud: Bool

    public init(choice: Choice, leavesFromCloud: Bool, machineName: String, machineIsCloud: Bool = true) {
        self.choice = choice
        self.leavesFromCloud = leavesFromCloud
        self.machineName = machineName
        self.machineIsCloud = machineIsCloud
    }

    /// The choice a click makes: every site from the side the page does not load from now.
    public var toggled: Choice { leavesFromCloud ? .local : .cloud }
}

/// Per-tab chrome state hooks driven by `CmuxNextRemoteLocalhostService` (`BrowserChromeTabState` conforms in `CmuxNextBrowser`).
@MainActor
public protocol BrowserEgressChromeState: AnyObject {
    var egressSwitch: ((URL?) -> BrowserEgressSwitch?)? { get set }
    var onEgressChoice: ((BrowserEgressSwitch.Choice) -> Void)? { get set }
    var onPageURLChange: ((URL?) -> Void)? { get }
    func refreshEgressSwitch()
    func holdAddress(whileWaking held: BrowserTabState)
}

/// Live browser tab entry driven by `CmuxNextRemoteLocalhostService` (`BrowserEntry` conforms in `CmuxNextBrowser`).
@MainActor
public protocol BrowserLiveTabEntry: AnyObject {
    var tab: any BrowserTab { get }
    var renderChromeView: NSView? { get }
    var egressChromeState: any BrowserEgressChromeState { get }
    var effectiveURL: URL? { get }
    var effectiveState: BrowserTabState { get }
    func close()
}
