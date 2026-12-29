import AppKit

/// macOS's own list of one-time codes (codes from Messages and Mail) under a web page's code
/// field, in both engines: the list Safari shows, and AppKit shows under any app's text field
/// whose `contentType` is `.oneTimeCode` (CMUX-1254).
///
/// Why cmux asks for it itself. AppKit offers codes to a view that is no `NSTextField` or
/// `NSTextView` (a `WKWebView`, Chromium's `RenderWidgetHostViewCocoa`, the terminal) only in its
/// "delivered codes in any field" mode, and it never knows that a web page's focused field takes a
/// code. Two things turn that mode off in cmux:
/// - cmux's `Info.plist` sets `NSAutoFillRequiresTextContentTypeForOneTimeCodeOnMac` (#10901), so
///   the terminal and cmux's own fields never show codes; the system service then refuses the mode
///   for the whole app;
/// - in an app that bundles Chromium, AppKit offers the mode only to Chromium's own view, never to
///   a `WKWebView`.
///
/// So the page tells cmux when a code field has focus (``OneTimeCodeFieldScript``, an isolated
/// world, geometry only), and cmux asks the same system service AppKit asks for a `.oneTimeCode`
/// text field (SafariPlatformSupport's `displayOTPAutoFillRelativeToRect:ofView:completionHandler:`)
/// to show its list there (``SystemOneTimeCodeService``). The system draws and owns the list; cmux sees a code only when the person
/// picks one, and then types it into the page's field from the isolated world
/// (``BrowserTab/fillVerificationCode(_:)``), never submitting. Agent-driven tabs get no list.
///
/// The system service has one list for the whole app, so the app has one of these
/// (``BrowserSharedStores/oneTimeCodes``, both engines' pages): it knows which page the list shows
/// under, and a page that left its field hides the list only while the list is its own.
@MainActor
final class SystemOneTimeCodeList {
    private enum Source {
        /// The system service, not looked up yet.
        case system
        /// The framework is being mapped off the main thread.
        case loading
        /// The service (nil: this macOS has none).
        case ready(SystemOneTimeCodeService?)
    }

    private var source: Source
    /// Whether cmux is the active app (the list is for the person at the keyboard).
    private let appIsActive: @MainActor () -> Bool
    /// The page view the list shows over now.
    private weak var shownOver: NSView?
    /// The last report while the service loads: applied once it is ready.
    private var pending: (report: OneTimeCodeFieldReport, page: () -> (any BrowserTab, NSView)?)?

    /// The app's list, on the system service.
    convenience init() {
        self.init(source: .system)
    }

    /// A list on `service` (tests).
    convenience init(service: SystemOneTimeCodeService?, appIsActive: @escaping @MainActor () -> Bool = { NSApp.isActive }) {
        self.init(source: .ready(service), appIsActive: appIsActive)
    }

    private init(source: Source, appIsActive: @escaping @MainActor () -> Bool = { NSApp.isActive }) {
        self.source = source
        self.appIsActive = appIsActive
    }

    /// Whether the list shows now (tests, diagnostics).
    var isShown: Bool { shownOver != nil }

    /// A tab's focus watcher reported: show the list under the focused code field, or hide it when
    /// that tab's field was left.
    /// - Parameters:
    ///   - report: The watcher's report.
    ///   - tab: The tab whose page reported.
    ///   - page: The view the page draws in (its viewport is the anchor's frame): the web view, not a
    ///     container that also holds a docked inspector.
    func update(_ report: OneTimeCodeFieldReport, in tab: any BrowserTab, page: NSView) {
        switch source {
        case .ready(let service):
            guard let service else { return }
            apply(report, in: tab, page: page, service: service)
        case .loading:
            pending = (report, Self.weakly(tab, page))
        case .system:
            source = .loading
            pending = (report, Self.weakly(tab, page))
            Task {
                await SystemOneTimeCodeService.loadFramework()
                let service = SystemOneTimeCodeService.system()
                self.source = .ready(service)
                guard let pending = self.pending, let found = pending.page(), let service else { return }
                self.pending = nil
                self.apply(pending.report, in: found.0, page: found.1, service: service)
            }
        }
    }

    private func apply(_ report: OneTimeCodeFieldReport, in tab: any BrowserTab, page view: NSView, service: SystemOneTimeCodeService) {
        switch report {
        case .left:
            guard shownOver === view else { return }
            shownOver = nil
            service.dismiss()
        case .focused(let anchor):
            guard !tab.isAgentDriven, let window = view.window, window.isVisible, appIsActive(),
                  let rect = Self.fieldRect(anchor, in: view) else { return }
            shownOver = view
            // The service places its list under a rect in the window's coordinates, whatever view it
            // is given (measured on macOS 27 with a real code: a view rect showed at the window's corner).
            service.show(view.convert(rect, to: nil), view) { [weak tab, weak self, weak view] code in
                if let self, let view, self.shownOver === view { self.shownOver = nil }
                guard let tab else { return }
                Task { _ = await tab.fillVerificationCode(code) }
            }
        }
    }

    /// A report's tab and page, held weakly while the service loads.
    private static func weakly(_ tab: any BrowserTab, _ page: NSView) -> () -> (any BrowserTab, NSView)? {
        { [weak tab, weak page] in
            guard let tab, let page else { return nil }
            return (tab, page)
        }
    }

    /// The field's rect in `view`'s coordinates; nil for an empty view.
    static func fieldRect(_ anchor: VerificationFieldAnchor, in view: NSView) -> CGRect? {
        let size = view.bounds.size
        guard size.width > 0, size.height > 0 else { return nil }
        let field = anchor.rect(in: size)
        return view.isFlipped ? field : CGRect(x: field.minX, y: size.height - field.maxY, width: field.width, height: field.height)
    }
}
