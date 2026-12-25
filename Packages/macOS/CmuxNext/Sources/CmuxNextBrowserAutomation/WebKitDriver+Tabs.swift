import CmuxNextBrowserCore
import Foundation
import WebKit

extension WebKitDriver {
    func tabsList(_ params: DriverParams) throws(DriverError) -> DriverJSON {
        let all = try params.bool("all")
        let tabs = provider?.automationTabs(all: all) ?? []
        return .array(tabs.map { entry in
            var row: [String: DriverJSON] = [
                "targetId": .string(entry.tab.id.rawValue),
                "title": .string(entry.tab.webView.title ?? ""),
                "url": .string(entry.tab.webView.url?.absoluteString ?? "about:blank"),
                "active": .bool(entry.isActive),
                "windowId": .string(entry.windowID),
            ]
            if let opener = entry.openerID { row["openerTargetId"] = .string(opener.rawValue) }
            return .object(row)
        })
    }

    func tabsOpen(_ params: DriverParams, place: AutomationTabPlace) async throws(DriverError) -> DriverJSON {
        guard let provider else { throw DriverError(.closed, "tabs.open: the browser is gone") }
        let raw = try params.optionalString("url")
        let url = try raw.map { raw throws(DriverError) in try Self.navigableURL(raw, method: "tabs.open") }
        let tab: any BrowserAutomationWebKitTab
        do {
            tab = try await provider.openAutomationTab(url: nil, place: place)
        } catch {
            throw DriverError(.unsupported, "tabs.open: \(error.localizedDescription)")
        }
        let session = session(for: tab)
        if let url {
            let ticket = session.waits.beginNavigation(requestedURL: url) { tab.startLoad(url) }
            do {
                try await session.waits.reach(.commit, for: ticket, timeout: try params.timeout(), what: "tabs.open")
            } catch {
                // The host never learns this tab's id, so it may not stay open.
                tabClosedByDriver(tab)
                throw error
            }
        }
        return .object(["targetId": .string(tab.id.rawValue)])
    }

    func tabsClose(_ params: DriverParams) async throws(DriverError) -> DriverJSON {
        if try params.optionalString("reason") == "session_end" {
            // The host closes the session's own tabs at its end, for either engine.
            let id = try params.string("targetId")
            let page = provider?.automationTabs(all: true).first { $0.tab.id.rawValue == id }?.tab
            // A tab the app keeps stays driven; only a tab that closes leaves the session.
            guard await provider?.endSessionTab(id) == true else { return .null }
            if let page {
                AgentWorld.uninstall(from: page.webView.configuration.userContentController)
                tabClosed(page.id)
            }
            return .null
        }
        let (tab, _) = try target(params)
        tabClosedByDriver(tab)
        return .null
    }

    private func tabClosedByDriver(_ tab: any BrowserAutomationWebKitTab) {
        AgentWorld.uninstall(from: tab.webView.configuration.userContentController)
        tabClosed(tab.id)
        provider?.closeAutomationTab(tab.id)
    }

    /// An absolute URL with a scheme; a bare host gets https, as the
    /// runtime's checkNavigableURL allows.
    static func navigableURL(_ raw: String, method: String) throws(DriverError) -> URL {
        if let url = URL(string: raw), let scheme = url.scheme, !scheme.isEmpty { return url }
        if let url = URL(string: "https://\(raw)"), url.host != nil { return url }
        throw DriverError(.invalid, "\(method): Cannot navigate to invalid URL \(raw)")
    }

    /// Selecting a tab changes the user's view, so the host passes it only
    /// for origin `user` or `focus: true`.
    /// The App owns selection for both engines: a Chromium tab it lets
    /// agents drive is accepted too (the WebKit driver never holds it).
    func tabsActivate(_ params: DriverParams) throws(DriverError) -> DriverJSON {
        let raw = try params.string("targetId")
        guard let provider, provider.isDrivable(raw) else { throw DriverError(.notFound, "\(params.method): no tab \(raw)") }
        provider.activateAutomationTab(BrowserTabID(rawValue: raw))
        return .null
    }

    /// Answers from native state, so it works while a JavaScript dialog
    /// blocks page script.
    func tabInfo(_ params: DriverParams) throws(DriverError) -> DriverJSON {
        let (tab, session) = try target(params)
        let webView = tab.webView
        let scale = webView.pageZoom * webView.magnification
        let width = webView.bounds.width / (scale > 0 ? scale : 1)
        let height = webView.bounds.height / (scale > 0 ? scale : 1)
        let loadState = webView.isLoading ? (session.waits.state ?? .commit) : .load
        return .object([
            "url": .string(webView.url?.absoluteString ?? "about:blank"),
            "title": .string(webView.title.flatMap { $0.isEmpty ? nil : $0 } ?? session.lastTitle ?? ""),
            "loadState": .string(loadState.name),
            "viewport": .object(["width": .number(width.rounded()), "height": .number(height.rounded())]),
            "deviceScaleFactor": .number(Double(webView.window?.backingScaleFactor ?? 2)),
        ])
    }

    func tabNavigate(_ params: DriverParams) async throws(DriverError) -> DriverJSON {
        let (tab, session) = try target(params)
        let raw = try params.string("url")
        let url = try Self.navigableURL(raw, method: "tab.navigate")
        let until = LoadState(name: try params.optionalString("waitUntil") ?? "load") ?? .load
        let ticket = session.waits.beginNavigation(requestedURL: url) { tab.startLoad(url) }
        try await session.waits.reach(until, for: ticket, timeout: try params.timeout(), what: "page.goto")
        return .object(["url": .string(tab.webView.url?.absoluteString ?? raw)].merging(Self.status(tab)) { $1 })
    }

    func tabHistory(_ params: DriverParams) async throws(DriverError) -> DriverJSON {
        let (tab, session) = try target(params)
        let delta = try params.number("delta")
        let list = tab.webView.backForwardList
        guard let item = delta < 0 ? list.backItem : list.forwardItem else { return .null }
        // The blank page a tab opened on is not an entry to go back to.
        if delta < 0, list.backList.count == 1, item.url.absoluteString == "about:blank" { return .null }
        let until = LoadState(name: try params.optionalString("waitUntil") ?? "load") ?? .load
        let ticket = session.waits.beginNavigation { delta < 0 ? tab.startGoBack() : tab.startGoForward() }
        try await session.waits.reach(until, for: ticket, timeout: try params.timeout(), what: delta < 0 ? "page.goBack" : "page.goForward")
        return .object(["url": .string(tab.webView.url?.absoluteString ?? "")].merging(Self.status(tab)) { $1 })
    }

    func tabReload(_ params: DriverParams) async throws(DriverError) -> DriverJSON {
        let (tab, session) = try target(params)
        let until = LoadState(name: try params.optionalString("waitUntil") ?? "load") ?? .load
        let ticket = session.waits.beginNavigation { tab.startReload() }
        try await session.waits.reach(until, for: ticket, timeout: try params.timeout(), what: "page.reload")
        return .object(Self.status(tab))
    }

    /// `status`: the HTTP status of the page the tab shows, when it came over
    /// HTTP (`page.goto()` returns a `Response` only then).
    static func status(_ tab: any BrowserAutomationWebKitTab) -> [String: DriverJSON] {
        guard let url = tab.webView.url, let status = tab.mainFrameStatuses.status(for: url) else { return [:] }
        return ["status": .number(Double(status))]
    }
}
