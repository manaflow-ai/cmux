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
    /// Whether this tab is shown on the iPhone rather than mirrored, without creating a web view.
    func isNativeBrowser(_ tab: WorkspaceTab) -> Bool {
        native.isNative(tab: tab.id, macID: store.workspace(id: workspaceID)?.macID)
    }

    /// The tab's already-instantiated phone page (nil if mirrored or not yet shown).
    func existingNativeBrowser(_ tab: WorkspaceTab) -> BrowserTabModel? {
        native.existingModel(tab: tab.id, macID: store.workspace(id: workspaceID)?.macID)
    }

    /// The tab's page on this iPhone, when the person opened it here instead of the mirror.
    func nativeBrowser(_ tab: WorkspaceTab) -> BrowserTabModel? {
        let macID = store.workspace(id: workspaceID)?.macID
        let existed = native.existingModel(tab: tab.id, macID: macID) != nil
        guard let model = native.model(tab: tab.id, macID: macID) else { return nil }
        if !existed { scheduleTabRefresh(tab.id) }
        return model
    }

    /// The Mac's page of a mirrored tab (nil: not linked, or the tab is on the iPhone).
    private func mirrored(_ tab: WorkspaceTab) -> StreamedBrowserModel? {
        guard !isNativeBrowser(tab) else { return nil }
        return streamed.model(tab: tab.id, url: tab.url, macID: store.workspace(id: workspaceID)?.macID)
    }

    /// Open on iPhone: the tab's page loads in this iPhone's own web view at the
    /// Mac's current address. The Mac's tab stays as it is (its stream pauses while
    /// hidden). A Mac `localhost:<port>` page opens here too when the Mac forwards
    /// `localhost` (`LocalhostForwarder`); a `file:` page and the like stay mirrored.
    public func openOnPhone(_ id: TabsKitTab.ID) {
        guard let tab = workspaceTab(id), tab.kind == .browser, let mirror = mirrored(tab) else { return }
        let url = mirror.url ?? tab.url
        let reach = PhoneReach(url)
        let readable = url.map { BrowserPagePlacement.isMacHTMLFile($0) && native.readMacHTML != nil } ?? false
        if let url, (reach == .macOnly && !readable) || (reach == .macLoopback && !native.canForward(macID: workspace?.macID)) {
            show("\(Self.addressLabel(url)) is on \(macName). It can only be mirrored.")
            CmuxMobileTheme.standard.haptics.error()
            return
        }
        let macName = macName
        native.open(tab: tab.id, macID: workspace?.macID, at: url) { [weak self] handedOver in
            if handedOver { self?.show("Opened on this iPhone, signed in as on \(macName).") }
        }
        // The person's tap shows in this turn: the tab's toolbar reads the phone's page now.
        refreshTab(tab.id)
        if native.macHandsSiteData(workspace?.macID) {
            show("Opened on this iPhone.")
        } else {
            show("Opened on this iPhone. Sign-ins on \(macName) don't carry over.")
        }
    }

    /// Mirror from the Mac again. When the person browsed on the iPhone, the Mac's
    /// tab goes to that page, so the mirror continues where they were.
    /// Not linked, the tab stays on the phone (nothing to mirror; its page is the newest there is).
    public func mirrorFromMac(_ id: TabsKitTab.ID) {
        guard let tab = workspaceTab(id), tab.kind == .browser, canMirror(tab),
              let mirror = streamed.model(tab: tab.id, url: tab.url, macID: workspace?.macID) else { return }
        // Already there (the person came back to where the Mac is): no reload of the Mac's page.
        if let carried = native.close(tab: tab.id, macID: workspace?.macID), carried != mirror.url {
            mirror.navigate(to: carried.absoluteString)
        }
        refreshTab(tab.id)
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
        if announce, let notice = decision.notice(macName: macName) { show(notice) }
    }

    /// Whether the tab can switch between the Mac's page and this iPhone's (linked to its Mac).
    func canOpenOnPhone(_ tab: WorkspaceTab) -> Bool { canMirror(tab) }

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
