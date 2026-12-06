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
    private var pending: (report: OneTimeCodeFieldReport, tab: () -> (any BrowserTab)?)?

    /// A page's list, on the system service (each page's verification channel holds one:
    /// `WebKitVerificationHandler`, `CEFVerificationBridge`).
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
    func update(_ report: OneTimeCodeFieldReport, in tab: any BrowserTab) {
        switch source {
        case .ready(let service):
            guard let service else { return }
            apply(report, in: tab, service: service)
        case .loading:
            pending = (report, { [weak tab] in tab })
        case .system:
            source = .loading
            pending = (report, { [weak tab] in tab })
            Task {
                await SystemOneTimeCodeService.loadFramework()
                let service = SystemOneTimeCodeService.system()
                self.source = .ready(service)
                guard let pending = self.pending, let tab = pending.tab(), let service else { return }
                self.pending = nil
                self.apply(pending.report, in: tab, service: service)
            }
        }
    }

    private func apply(_ report: OneTimeCodeFieldReport, in tab: any BrowserTab, service: SystemOneTimeCodeService) {
        let view = tab.contentView
        switch report {
        case .left:
            guard shownOver === view else { return }
            shownOver = nil
            service.dismiss()
        case .focused(let anchor):
            guard !tab.isAgentDriven, let window = view.window, window.isVisible, appIsActive(),
                  let rect = Self.fieldRect(anchor, in: view) else { return }
            shownOver = view
            service.show(rect, view) { [weak tab, weak self, weak view] code in
                if let self, let view, self.shownOver === view { self.shownOver = nil }
                guard let tab else { return }
                Task { _ = await tab.fillVerificationCode(code) }
            }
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
