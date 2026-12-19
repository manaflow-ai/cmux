#if os(iOS)
import CmuxMobileBrowserStream
import CmuxMobileDesign
import CmuxMobileModel
import CmuxTabsKit
import Foundation
import OSLog

private let placementLog = Logger(subsystem: "dev.cmux.mobile", category: "tabs")

/// Open on iPhone / Mirror from <Mac>: a linked browser tab shows the Mac's page
/// (mirrored) or loads it in this iPhone's own web view (`NativeBrowserTabs`).
extension WorkspaceTabsSource {
    /// The tab's page on this iPhone, when the person opened it here instead of the mirror.
    func nativeBrowser(_ tab: WorkspaceTab) -> BrowserTabModel? {
        native.model(tab: tab.id, macID: store.workspace(id: workspaceID)?.macID)
    }

    /// The Mac's page of a mirrored tab (nil: not linked, or the tab is on the iPhone).
    private func mirrored(_ tab: WorkspaceTab) -> StreamedBrowserModel? {
        guard nativeBrowser(tab) == nil else { return nil }
        return streamed.model(tab: tab.id, url: tab.url, macID: store.workspace(id: workspaceID)?.macID)
    }

    /// Open on iPhone: the tab's page loads in this iPhone's own web view at the
    /// Mac's current address. The Mac's tab stays as it is (its stream pauses while
    /// hidden). A Mac `localhost:<port>` page opens here too when the Mac forwards
    /// `localhost` (`LocalhostForwarder`); a `file:` page and the like stay mirrored.
    public func openOnPhone(_ id: TabsKitTab.ID) {
        guard let tab = workspaceTab(id), tab.kind == .browser, let mirror = mirrored(tab) else { return }
        let url = mirror.url ?? tab.url
        // A page only the Mac can load has no Open on iPhone row (`canOpenOnPhone`).
        guard phoneCanLoad(url) else { return }
        // The Mac's sign-in for the page comes with it when the person allows it (`MacSignIns`).
        native.open(tab: tab.id, macID: workspace?.macID, at: url, trigger: .openOnIPhone)
        // The person's tap shows in this turn: the tab's toolbar reads the phone's page now.
        refreshTab(tab.id)
    }

    /// Mirror from the Mac again. When the person browsed on the iPhone, the Mac's
    /// tab goes to that page, so the mirror continues where they were.
    /// Not linked, the tab stays on the phone (nothing to mirror; its page is the newest there is).
    /// False when there was nothing to mirror (no link to the Mac now): the tab stays here.
    @discardableResult
    public func mirrorFromMac(_ id: TabsKitTab.ID) -> Bool {
        guard let tab = workspaceTab(id), tab.kind == .browser, canMirror(tab),
              let mirror = streamed.model(tab: tab.id, url: tab.url, macID: workspace?.macID) else { return false }
        // Already there (the person came back to where the Mac is, or the phone could not show
        // the Mac's own page): no reload of the Mac's page.
        if let carried = native.close(tab: tab.id, macID: workspace?.macID), carried != (mirror.url ?? tab.url) {
            // The phone's address as it is, not re-read as typed text.
            mirror.navigate(to: carried)
        }
        refreshTab(tab.id)
        return true
    }

    /// A browser tab this iPhone just opened (New Browser Tab, a page's new-tab link,
    /// Open in New Tab, a terminal's Cmd-click): placed by Settings → Browser → Open New
    /// Pages at once, so it shows where the rule says when it comes up. Says so when the
    /// page lands on the phone.
    func placeNewBrowserTab(_ tab: WorkspaceTab, announce: Bool) {
        guard tab.kind == .browser else { return }
        let decision = native.place(tab: tab.id, macID: workspace?.macID ?? store.workspace(id: workspaceID)?.macID, url: tab.url)
        guard let decision else { return }
        placementLog.info("browser placement \(tab.id, privacy: .public): \(decision.target.rawValue, privacy: .public) (\(decision.reason.rawValue, privacy: .public))")
        refreshTab(tab.id)
        if announce, let notice = decision.notice(macName: macName) { show(notice, symbol: ToastSymbol.info) }
    }

    /// Whether the tab's mirrored page can load in this iPhone's own web view (linked to its Mac):
    /// not for an address only the Mac reaches (its `file:` page, or its `localhost` when the
    /// Mac doesn't forward it), so the menu offers nothing that would only refuse.
    func canOpenOnPhone(_ tab: WorkspaceTab) -> Bool {
        guard canMirror(tab), let mirror = mirrored(tab) else { return false }
        return phoneCanLoad(mirror.url ?? tab.url)
    }

    /// Whether this iPhone's web view can load `url`, a page of this workspace's Mac.
    private func phoneCanLoad(_ url: URL?) -> Bool {
        guard let url else { return true }
        switch PhoneReach(url) {
        case .macOnly: return BrowserPagePlacement.isMacHTMLFile(url) && native.readMacHTML != nil
        case .macLoopback: return native.canForward(macID: workspace?.macID)
        default: return true
        }
    }

    /// Linked to the tab's Mac: its page can be mirrored.
    func canMirror(_ tab: WorkspaceTab) -> Bool {
        tab.kind == .browser && streamed.isLive
    }

    /// `localhost:3000`, `example.com`, or a file's name.
    static func addressLabel(_ url: URL) -> String {
        if url.isFileURL { return url.lastPathComponent }
        guard let host = url.host(percentEncoded: false) else { return url.absoluteString }
        return url.port.map { "\(host):\($0)" } ?? host
    }
}
#endif
