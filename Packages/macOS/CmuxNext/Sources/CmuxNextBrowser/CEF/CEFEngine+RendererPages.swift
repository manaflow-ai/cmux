public import AppKit
import Foundation

/// One live Chromium page (a browser tab or one of cmux's own pages, such as the agent page) and
/// the renderer processes that host its frames (`debug.cef_pages`).
public nonisolated struct CEFRendererPage: Sendable, Equatable {
    public var browserID: Int32
    /// The page URL's scheme and host (`cmux-page://cmux.agent`, `http://t3.localhost`), never its
    /// path or query.
    public var origin: String
    /// The full page URL and title, for `renderers.list` (`cmux app renderers`), which names the
    /// page a busy renderer pid hosts. `debug.cef_pages` keeps reporting only ``origin``.
    public var url: String = ""
    public var title: String = ""
    /// The content lifecycle hid the page (a background tab, a parked page).
    public var hidden: Bool
    /// Chromium still loads the page (its last loading-state report): Chrome's tab icon spins
    /// while it does, so a page that never ends its load keeps a compositor animation at idle.
    public var loading: Bool = false
    /// Chromium reports the page's renderer hung ("Page unresponsive").
    public var unresponsive: Bool = false
    /// The page's renderer ended and the sad tab shows (or shows when the tab is next shown).
    public var exited: Bool = false
    /// The person sees the page: its pane shows it and the content lifecycle did not hide it.
    public var onScreen: Bool = false
    /// Renderers the hidden-hang bound ended for this page (``BrowserHiddenHangBound``).
    public var hangEnds: Int = 0
    /// Renderer client ids (the `--renderer-client-id=` of the helper processes that host its frames).
    public var rendererClients: [Int32]
}

extension CEFEngine {
    /// The most cmux pages the fork puts in one renderer (``CEFSwitches/pagesPerRenderer``).
    public static var cmuxPagesPerRenderer: Int { CEFSwitches.pagesPerRenderer }

    /// Every live Chromium page, by browser id, so a bench can name each renderer process's role
    /// (scripts/cmux-next/bench_power.py, scenario `loaded`). Read on request only: one shim call
    /// per page, no observation and no timer.
    public var rendererPages: [CEFRendererPage] {
        CEFRuntime.shared.tabsByBrowser.sorted { $0.key < $1.key }.map { browser, tab in
            let clients: [Int32] = if case .chromiumRendererClients(let ids) = tab.contentProcesses { ids } else { [] }
            var page = CEFRendererPage(browserID: browser, origin: Self.origin(of: tab.state.url),
                                       hidden: tab.isContentHidden, rendererClients: clients)
            page.url = tab.state.url?.absoluteString ?? ""
            page.title = tab.state.title ?? ""
            page.loading = tab.chromiumLoading
            page.unresponsive = tab.state.isUnresponsive
            page.exited = tab.state.processExit != nil
            page.onScreen = tab.isOnScreenForHang
            page.hangEnds = tab.hiddenHangBound.ends
            return page
        }
    }

    /// What the cmux page collector did so far (`CEFPageRendererGC.stats`), for `debug.cef_pages`.
    public var pageCollectorStats: [String: Int] { CEFRuntime.shared.pageRendererGC.stats }

    /// Runs DevTools `method` on the live page `browserID` (`debug.cef_page_devtools`: the idle
    /// bench's page metrics and CPU profile). Nil when no live page has that id.
    public func devTools(browserID: Int32, method: String, params: [String: any Sendable],
                         timeout: Duration = .seconds(5)) async throws -> String? {
        guard let tab = CEFRuntime.shared.tabsByBrowser[browserID] else { return nil }
        return try await tab.devTools(method: method, params: params, timeout: timeout)
    }

    /// The browser id of the live page whose content view is `view` (a cmux page's Chromium view,
    /// such as an agent pane's ``focusTarget``), so `renderers.list` can name its owning tab.
    public func browserID(showing view: NSView) -> Int32? {
        CEFRuntime.shared.tabsByBrowser.first { $0.value.contentView === view }?.key
    }

    /// The pid of the renderer process hosting the live page whose content view is `view` (an agent
    /// pane's ``focusTarget``), from `helpers` (``ChromiumHelperProcess/list(parent:)``, read once per
    /// request by the caller). Nil when no live page shows `view` or its renderer is not up. Lets
    /// `agent.chat.memory` (`cmux app chat memory`, `cmux app perf doctor`) name a Chromium chat's
    /// process the way it names a WebKit chat's WebContent process.
    public func rendererPid(showing view: NSView, helpers: [ChromiumHelperProcess]) -> Int32? {
        guard let browser = browserID(showing: view), let tab = CEFRuntime.shared.tabsByBrowser[browser],
              case .chromiumRendererClients(let clients) = tab.contentProcesses else { return nil }
        return Self.rendererPid(clients: clients, helpers: helpers)
    }

    /// ``rendererPid(showing:helpers:)`` for each of `views`, by the view's `ObjectIdentifier`, listing
    /// the helpers once (their argv is cached per pid). Views it cannot name are left out.
    public func rendererPids(showing views: [NSView]) -> [ObjectIdentifier: Int32] {
        guard !views.isEmpty else { return [:] }
        let helpers = ChromiumHelperProcess.list()
        var out: [ObjectIdentifier: Int32] = [:]
        for view in views {
            if let pid = rendererPid(showing: view, helpers: helpers) { out[ObjectIdentifier(view)] = pid }
        }
        return out
    }

    /// The first of `clients` (a page's renderer client ids, main frame first) whose renderer helper is
    /// live in `helpers`.
    nonisolated static func rendererPid(clients: [Int32], helpers: [ChromiumHelperProcess]) -> Int32? {
        var byClient: [Int32: Int32] = [:]
        for helper in helpers { if case .renderer(let client) = helper.kind { byClient[client] = helper.pid } }
        return clients.lazy.compactMap { byClient[$0] }.first
    }

    nonisolated static func origin(of url: URL?) -> String {
        guard let url, let scheme = url.scheme else { return "" }
        guard let host = url.host(), !host.isEmpty else { return scheme + ":" }
        return "\(scheme)://\(host)"
    }
}
