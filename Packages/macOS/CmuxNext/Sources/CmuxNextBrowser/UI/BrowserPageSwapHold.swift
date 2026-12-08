public import AppKit
import CmuxNextDesign
import CmuxNextWakeups
public import Foundation

/// Instance-owned paint-settle hook for pages that can swap in behind a painted outgoing page (`CEFTab`, `MockBrowserTab`).
@MainActor
protocol BrowserSwapPaintReporting: AnyObject {
    var awaitsSwapPaint: Bool { get }
    var onSwapSettled: (@MainActor () -> Void)? { get set }
}

/// Transfers ownership of an outgoing `BrowserEntry` from `reroute` into `BrowserChromeView`'s swap hold.
/// If no visible chrome claims it (background tab or suspended pane), `closeIfUnclaimed()` closes it immediately.
@MainActor
public final class BrowserPageSwapHandoff: Sendable {
    private var outgoing: BrowserEntry?
    private var claimed = false

    public init(outgoing: BrowserEntry) {
        self.outgoing = outgoing
    }

    /// True when this handoff is still unclaimed and its outgoing tab is `leaving`.
    func matches(_ leaving: any BrowserTab) -> Bool {
        !claimed && outgoing?.tab === leaving
    }

    /// Matches the leaving page currently shown by `chrome` and transfers ownership to the hold.
    func claimIfMatching(_ leaving: any BrowserTab) -> BrowserEntry? {
        guard !claimed, let outgoing, outgoing.tab === leaving else { return nil }
        claimed = true
        self.outgoing = nil
        return outgoing
    }

    /// Closes the outgoing entry when no chrome claimed it during `hooks.ready()`.
    public func closeIfUnclaimed() {
        guard !claimed, let outgoing else { return }
        claimed = true
        self.outgoing = nil
        outgoing.close()
    }
}

/// Keeps the outgoing painted page covering `BrowserChromeView.contentContainer` while a same-tab store swap
/// (`reroute`) boots and paints its replacement page underneath, then swaps atomically with zero flash.
@MainActor
final class BrowserPageSwapHold {
    /// Bounded wait before revealing an incoming page that has not settled its first paint yet.
    static let defaultLimit: Duration = .milliseconds(900)

    var clock: any Clock<Duration> = ContinuousClock() {
        didSet { deadline = DemandTimer(owner: "BrowserPageSwapHold", clock: clock) }
    }
    var limit: Duration = BrowserPageSwapHold.defaultLimit
    /// Armed by `BrowserChromeTabSwitch.bind` for the immediately following `chrome.tab = tab` assignment.
    var pendingHandoff: BrowserPageSwapHandoff?

    private var outgoing: BrowserEntry?
    private weak var incoming: (any BrowserTab)?
    private weak var chrome: BrowserChromeView?
    private var deadline = DemandTimer(owner: "BrowserPageSwapHold")
    private var token: UInt64 = 0

    /// True while an outgoing page is held visually on top of an unpainted replacement.
    var isActive: Bool { outgoing != nil }
    /// True while a child-window incoming page must stay masked so the outgoing child window stays cleanly visible.
    var occludesIncomingChildWindow: Bool { outgoing != nil && incoming?.presentation == .childWindow }

    /// Mounts `tab` in `chrome.contentContainer`, holding `old` visually on top if a swap handoff was armed
    /// and `tab` has not settled its first paint yet.
    static func attach(_ tab: any BrowserTab, replacing old: (any BrowserTab)?, on chrome: BrowserChromeView) {
        let area = BrowserPageArea(container: chrome.contentContainer)
        let hold = chrome.pageSwapHold
        if let old, old !== tab {
            if hold.beginIfArmed(outgoingTab: old, incoming: tab, in: chrome) { return }
            hold.cancel()
            area.leave(old.contentView, parks: chrome.parksLeavingPage)
            (old.contentView as? any BrowserPagePaneMotionHolding)?.holdPage(for: nil)
            area.show(tab.contentView)
        } else {
            area.show(tab.contentView)
        }
    }

    private static func awaitsPaint(_ tab: any BrowserTab) -> Bool {
        (tab as? any BrowserSwapPaintReporting)?.awaitsSwapPaint ?? false
    }

    private static func whenSettled(_ tab: any BrowserTab, _ body: @escaping @MainActor () -> Void) {
        guard let reporting = tab as? any BrowserSwapPaintReporting, reporting.awaitsSwapPaint else { return body() }
        reporting.onSwapSettled = body
    }

    private static func dropWaiters(for tab: any BrowserTab) {
        (tab as? any BrowserSwapPaintReporting)?.onSwapSettled = nil
    }

    static func seedRerouteArtifacts(from old: any BrowserTab, to new: any BrowserTab, sameHost: Bool) {
        if old.profileID == new.profileID,
           let oldExt = old as? any BrowserExtensionActionHosting, !oldExt.extensionActions.isEmpty {
            if let cef = new as? CEFTab, cef.extensionActions.isEmpty {
                cef.extensionActions = oldExt.extensionActions
            } else if let mock = new as? MockBrowserTab, mock.extensionActions.isEmpty {
                mock.extensionActions = oldExt.extensionActions
            }
        }
        guard sameHost, let favicon = old.favicon, new.favicon == nil else { return }
        if let cef = new as? CEFTab {
            cef.favicon = favicon
        } else if let mock = new as? MockBrowserTab {
            mock.favicon = favicon
        }
    }

    private func beginIfArmed(outgoingTab: any BrowserTab, incoming: any BrowserTab, in chrome: BrowserChromeView) -> Bool {
        guard let handoff = pendingHandoff else { return false }
        pendingHandoff = nil
        let area = BrowserPageArea(container: chrome.contentContainer)
        guard let candidate = handoff.claimIfMatching(outgoingTab) else { return false }
        let waits = Self.awaitsPaint(incoming)
        // Rapid double-toggle while an earlier hold is still covering the viewport: keep the already-painted
        // original page on top and retire the unpainted intermediate candidate right away.
        if let kept = outgoing {
            if let prior = self.incoming { Self.dropWaiters(for: prior) }
            candidate.tab.contentView.removeFromSuperview()
            candidate.close()
            guard waits, kept.tab.contentView.superview === chrome.contentContainer, !kept.tab.contentView.isHidden else {
                reveal(token: nil)
                area.show(incoming.contentView)
                return true
            }
            arm(outgoing: kept, incoming: incoming, in: chrome, area: area)
            return true
        }
        guard waits, candidate.tab.contentView.superview === chrome.contentContainer, !candidate.tab.contentView.isHidden else {
            area.leave(candidate.tab.contentView, parks: false)
            candidate.close()
            area.show(incoming.contentView)
            return true
        }
        candidate.state.loads.stop()
        candidate.tab.setFocused(false)
        (candidate.tab.contentView as? any BrowserPagePaneMotionHolding)?.holdPage(for: nil)
        arm(outgoing: candidate, incoming: incoming, in: chrome, area: area)
        return true
    }

    private func arm(outgoing: BrowserEntry, incoming: any BrowserTab, in chrome: BrowserChromeView, area: BrowserPageArea) {
        token &+= 1
        let activeToken = token
        self.outgoing = outgoing
        self.incoming = incoming
        self.chrome = chrome
        area.show(incoming.contentView, below: outgoing.tab.contentView)
        Self.whenSettled(incoming) { [weak self] in
            self?.reveal(token: activeToken)
        }
        deadline.schedule(after: limit) { @MainActor [weak self] in
            self?.reveal(token: activeToken)
        }
    }

    /// Reveals early when the incoming tab shows a native cmux error overlay or renderer crash screen.
    func noteIncomingState(_ state: BrowserTabState) {
        guard isActive else { return }
        if state.processExit != nil || (state.loadError != nil && state.loadError?.engineShowsPage == false) {
            reveal(token: nil)
        }
    }

    /// Atomically removes and closes the held outgoing page, uncovering the painted replacement.
    func reveal(token expected: UInt64? = nil) {
        guard let outgoing = self.outgoing, expected == nil || token == expected else { return }
        self.outgoing = nil
        let priorIncoming = incoming
        incoming = nil
        let hostChrome = chrome
        chrome = nil
        deadline.cancel()
        if let priorIncoming { Self.dropWaiters(for: priorIncoming) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        outgoing.tab.contentView.removeFromSuperview()
        outgoing.close()
        hostChrome?.updateOcclusion()
        CATransaction.commit()
    }

    /// Cancels any armed or active hold (tab switch, retirement, teardown) and closes the outgoing page.
    func cancel() {
        let unclaimed = pendingHandoff
        pendingHandoff = nil
        unclaimed?.closeIfUnclaimed()
        reveal(token: nil)
    }
}

extension BrowserChromeTabState {
    /// Seeds replacement page `page` with `old`'s extension actions and same-host favicon before install.
    public static func seedReroutePage(_ page: any BrowserTab, from old: any BrowserTab, sameHost: Bool) {
        BrowserPageSwapHold.seedRerouteArtifacts(from: old, to: page, sameHost: sameHost)
    }

    /// Carries resting toolbar and omnibar presentation from `old` onto this replacement tab state before
    /// binding so `BrowserChromeTabSwitch.restore` never flashes through an empty `OmnibarState()`.
    public func carryPresentation(from old: BrowserEntry, targetURL: URL?) {
        if let liveChrome = old.state.chrome, liveChrome.shows(old.state) {
            let liveOmnibar = liveChrome.addressBar.controller.state
            if !liveOmnibar.hasFocus {
                omnibar = liveOmnibar
            } else {
                omnibar = old.state.omnibar ?? targetURL.map { OmnibarState(pageURL: $0) }
            }
            find = liveChrome.shownFindBar.map { ($0.pill.query, $0.pill.matchCase) } ?? old.state.find
        } else {
            omnibar = old.state.omnibar ?? targetURL.map { OmnibarState(pageURL: $0) }
            find = old.state.find
        }
        if bookmarkStar == .hidden { bookmarkStar = old.state.bookmarkStar }
        modes.colorScheme = old.state.modes.colorScheme
        isOmnibarHidden = old.state.isOmnibarHidden
        hasKeyboard = old.state.hasKeyboard
    }

    /// Takes a pending swap handoff when it matches `leaving`, closing any unrelated stale handoff.
    func takePendingPageSwap(replacing leaving: any BrowserTab) -> BrowserPageSwapHandoff? {
        guard let handoff = pendingPageSwap else { return nil }
        pendingPageSwap = nil
        guard handoff.matches(leaving) else {
            handoff.closeIfUnclaimed()
            return nil
        }
        return handoff
    }
}
