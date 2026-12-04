import AppKit
import CmuxNextCompat
import Foundation

/// A page cmux allowed its location, until the helper's worker says whether it can read it (``CEFPageCapture``).
@MainActor struct PageLocationAllowance {
    weak var tab: CEFTab?
    /// The page's site, as the bar shows it.
    let site: String
}

/// Pages' location in the Screen Sharing helper (plans/cmux-next/browser-permissions-shared-helper.md §7.2), when
/// ``CEFPageCapture/servesLocation``: cmux's question is unchanged ("example.com wants to know your location."), and
/// its Allow (or cmux's site setting answering for the person) reaches Chromium only once the helper's worker runs,
/// because the shim opens the site's location session in it with a single-use consent for that answer
/// (`CEFShim/src/shim_location.mm`), for as long as a tab shows the site, as Chromium's one-time grant lasts.
/// CoreLocation then runs in the helper, so macOS asks for and charges the helper's own Location Services grant, and
/// a grant made later reaches the running worker with no restart of anything. cmux's site store keeps a remembered
/// Allow; Chromium never does (the shim keeps it out: `shim_site.mm`), so every use passes cmux's answer.
///
/// The bar tells the person when the helper cannot read the location (``BrowserPromptKind/helperLocationOff``):
/// Location Services off for the helper or for the Mac (with System Settings one click away), or a helper that did
/// not start. The page itself gets Chromium's own answer (PERMISSION_DENIED or POSITION_UNAVAILABLE).
///
/// The worker is shared with pages' screen shares: a share's probe that replaces a worker which read Screen
/// Recording off (CEFPageCapture+Requests.swift) ends pages' location sessions with it; the shim takes their grants
/// back, so a page asks again.
extension CEFPageCapture {
    /// `site` was allowed its location in `tab`. Starts the worker (or finds it running), then `proceed`s, which
    /// continues Chromium's request (the shim applies the Allow once and opens the tab's session first) and returns
    /// whether Chromium still waited on it. A helper that did not start is told in the bar; Chromium still gets the
    /// Allow, applied once, and the page's position is unavailable.
    func allowLocation(site: String, tab: CEFTab, proceed: @escaping () -> Bool) {
        // task-owner: one page's allowed location; ends once Chromium has the answer
        Task {
            let running = await startWorker()
            // The worker answers the session's open with the helper's status (``locationStatus(status:services:)``).
            if running { locationAllowances.append(PageLocationAllowance(tab: tab, site: site)) }
            let waited = proceed()
            if !waited, running { locationAllowances.removeLast() }
            if !running, waited { tellLocationOff(.notRunning, tab: tab, site: site) }
        }
    }

    /// The worker's `location` line: the helper's Location Services status (0 not determined, 1 denied, 2 allowed)
    /// and whether Location Services are on for the Mac. Pages allowed since the last one learn whether the helper
    /// can read their location; while macOS has not asked the helper yet they wait for its answer (the worker asks
    /// when a page watches).
    func locationStatus(status: Int, services: Bool) {
        guard !locationAllowances.isEmpty else { return }
        let off: BrowserHelperLocationOff? = !services ? .servicesOff : status == 1 ? .denied : nil
        guard off != nil || status == 2 else { return }
        let allowed = locationAllowances
        locationAllowances.removeAll()
        guard let off else { return }
        // One notice per tab, however many of its pages asked.
        var told = Set<ObjectIdentifier>()
        for allowance in allowed {
            guard let tab = allowance.tab, told.insert(ObjectIdentifier(tab)).inserted else { continue }
            tellLocationOff(off, tab: tab, site: allowance.site)
        }
    }

    /// The worker would not open the session of the page allowed in tab `browser` (its consent was refused): that
    /// page has no location, as if the helper had not started (the shim took Chromium's grant back). Pages of other
    /// tabs still wait for their own answer.
    func locationRefused(browser: Int32?) {
        guard let browser, let index = locationAllowances.firstIndex(where: { $0.tab?.browserID == browser }) else { return }
        let allowance = locationAllowances.remove(at: index)
        if let tab = allowance.tab { tellLocationOff(.notRunning, tab: tab, site: allowance.site) }
    }

    /// The bar's notice that the helper cannot read `site`'s location. Open System Settings shows Location Services;
    /// nothing waits on the answer.
    private func tellLocationOff(_ reason: BrowserHelperLocationOff, tab: CEFTab, site: String) {
        guard let helper else { return }
        logger.notice("a page's location is off in the helper: \(String(describing: reason), privacy: .public)")
        tab.enqueuePrompt(.helperLocationOff(helper: helper.name, reason: reason), origin: site) { response in
            guard response == .accept, let url = reason.settingsURL else { return }
            _ = NSWorkspace.shared.openInForeground(url)
        }
    }
}
