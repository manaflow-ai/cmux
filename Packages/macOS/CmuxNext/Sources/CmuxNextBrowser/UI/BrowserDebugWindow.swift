import CmuxNextCompat
public import AppKit
import CmuxNextDesign
import Foundation

/// Development hook until the App layer maps daemon browser tabs into panes:
/// a standalone window with one browser pane.
///
///   CMUX_NEXT_DEBUG_BROWSER=cef|webkit      engine
///   CMUX_NEXT_DEBUG_BROWSER_URL=<url>       first page (default example.com)
///   CMUX_NEXT_DEBUG_BROWSER_REPORT=<path>   JSON status file, rewritten on
///                                           every change (verification)
///   CMUX_NEXT_DEBUG_BROWSER_EVAL=<js>       evaluated after each load; the
///                                           result lands in the report
///   CMUX_NEXT_DEBUG_BROWSER_OPEN_EXTENSION=1 runs the first extension action
///                                           (opens its popup) once listed
///   CMUX_NEXT_NO_ACTIVATE=1                 never activate the app
public final class BrowserDebugWindow: NSObject, BrowserTabDelegate {
    private static var open: [BrowserDebugWindow] = []

    private let window: NSWindow
    private let chrome: BrowserChromeView
    private var tabs: [any BrowserTab]
    private let reportURL: URL?
    private var observation: ObservationLoop?
    private let evalScript = ProcessInfo.processInfo.environment["CMUX_NEXT_DEBUG_BROWSER_EVAL"]
    private var evalResult: String?
    private var evaluatedURL: URL?
    private var openExtension = ProcessInfo.processInfo.environment["CMUX_NEXT_DEBUG_BROWSER_OPEN_EXTENSION"] == "1"

    private let contextMenus = BrowserContextMenuBuilder.shared

    private init(tab: any BrowserTab, report: URL?, activate: Bool) {
        tabs = [tab]
        reportURL = report
        chrome = BrowserChromeView(tab: tab)
        window = NSWindow(
            contentRect: NSRect(x: 120, y: 120, width: 1100, height: 760),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered, defer: false
        )
        super.init()
        window.title = "cmux-next browser (\(tab.engineKind.rawValue))"
        window.isReleasedWhenClosed = false
        window.install(kind: .browserDebug, content: chrome, scope: .app, activeLook: nil) // no app window owns it (a dev hook)
        tab.delegate = self
        if !activate { WindowPlacement.noActivate = true }
        WindowPlacement.present(window)
        observe()
    }

    private func observe() {
        observation?.cancel()
        observation = ObservationLoop { [weak self] in self?.report() }
    }

    public func browserTab(_ tab: any BrowserTab, didRequest intent: BrowserTabIntent) {
        switch intent {
        case .adoptTab(let child, _):
            child.delegate = self
            tabs.append(child)
            chrome.tab = child
            observe()
        case .openPopup(let child, _):
            // The debug window has no panels: the popup becomes a tab.
            child.delegate = self
            tabs.append(child)
            chrome.tab = child
            observe()
        case .unhandledEscape, .unhandledKey, .resizePopup, .verificationPageWaiting, .designMode, .protectedMediaUnavailable:
            break
        case .devTools(let command):
            if let placement = command.placement { (tab as? any BrowserDevToolsHosting)?.performDevTools(placement) }
        case .goToHistoryEntry(let offset):
            (tab as? any BrowserBackForwardListing)?.goToEntry(offset: offset)
        case .takeFocus:
            chrome.perform(.focusAddressBar)
        case .openURL(let url, _):
            chrome.tab.load(url)
        case .close:
            tabs.removeAll { $0 === tab }
            if let next = tabs.last { chrome.tab = next; observe() } else { window.close() }
        case .download, .webNotification:
            break
        case .activate:
            chrome.tab = tab
            observe()
        case .contextMenu(let request):
            contextMenus.present(request, in: tab.contentView)
        case .notice(let text):
            chrome.showNotice(text)
        case .rerouteStore:
            // The debug window has no machines, so it never sets a guard.
            break
        case .openLocalFile:
            // The debug window has no file pages or WebKit tab to hand to.
            break
        }
    }

    private nonisolated struct ExtensionSummary: Encodable, Sendable {
        let id: String
        let name: String
        let badge: String
    }

    private nonisolated struct DebugReport: Encodable, Sendable {
        let engine: String
        let url: String
        let title: String
        let loading: Bool
        let tabs: Int
        let windowNumber: Int
        var error: String?
        var eval: String?
        var extensions: [ExtensionSummary]?
        var openedExtension: String?
    }

    private func report() {
        let tab = chrome.tab
        let state = tab.state
        var payload = DebugReport(
            engine: tab.engineKind.rawValue,
            url: state.url?.absoluteString ?? "",
            title: state.title ?? "",
            loading: state.isLoading,
            tabs: tabs.count,
            windowNumber: window.windowNumber,
            error: state.loadError?.message,
            eval: evalResult
        )
        if let script = evalScript, !state.isLoading, let url = state.url, url != evaluatedURL {
            evaluatedURL = url
            Task { [weak self] in
                let result: String
                do { result = String(describing: try await tab.evaluate(script, world: .page, gesture: .agent)) } catch { result = "error: \(error)" }
                self?.evalResult = result
                self?.report()
            }
        }
        if let extensions = tab as? any BrowserExtensionActionHosting {
            payload.extensions = extensions.extensionActions.map { ExtensionSummary(id: $0.id, name: $0.name, badge: $0.badge) }
            if openExtension, !state.isLoading, let first = extensions.extensionActions.first {
                openExtension = false
                let width = tab.contentView.bounds.width
                extensions.runExtensionAction(first.id, anchor: CGRect(x: width - 40, y: 0, width: 32, height: 32))
                payload.openedExtension = first.id
            }
        }
        guard let url = reportURL else { return }
        reportWriteTask = Self.enqueueReportWrite(payload, to: url, after: reportWriteTask)
    }

    private var reportWriteTask: Task<Void, Never>?

    private static func enqueueReportWrite(_ report: DebugReport, to url: URL, after previous: Task<Void, Never>?) -> Task<Void, Never> {
        Task.detached(priority: .utility) {
            await previous?.value
            guard let data = try? JSONCoders.encodePrettySorted(report) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }

    static func enqueueReportWrite(_ data: Data, to url: URL, after previous: Task<Void, Never>?) -> Task<Void, Never> {
        Task.detached(priority: .utility) {
            await previous?.value
            try? data.write(to: url, options: .atomic)
        }
    }
}
