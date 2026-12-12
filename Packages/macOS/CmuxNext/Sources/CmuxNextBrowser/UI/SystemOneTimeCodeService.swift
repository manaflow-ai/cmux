import AppKit
import CmuxNextWakeups
import ObjectiveC
import os

/// The seam to macOS's one-time code list: SafariPlatformSupport's `SPSafariPlatformSupport`, the
/// service AppKit's `NSAutoFillHeuristicController` asks to show codes from Messages and Mail under
/// a text field whose `contentType` is `.oneTimeCode` (`displayOTPAutoFillRelativeToRect:ofView:
/// completionHandler:`, then `dismissAutoFill`). ``SystemOneTimeCodeList`` holds one; tests pass a fake.
struct SystemOneTimeCodeService {
    /// Shows the list under `rect`, in the coordinates of `view`'s window; `picked` gets the code the person picks.
    var show: @MainActor (_ rect: CGRect, _ view: NSView, _ picked: @escaping @MainActor @Sendable (String) -> Void) -> Void
    /// Hides the list.
    var dismiss: @MainActor () -> Void

    init(show: @escaping @MainActor (CGRect, NSView, @escaping @MainActor @Sendable (String) -> Void) -> Void,
         dismiss: @escaping @MainActor () -> Void) {
        self.show = show
        self.dismiss = dismiss
    }

    private static let log = Logger(subsystem: "com.cmuxterm.app.next", category: "one-time-code")
    private nonisolated static let frameworkPath = "/System/Library/PrivateFrameworks/SafariPlatformSupport.framework/SafariPlatformSupport"

    private typealias Show = @convention(c) (AnyObject, Selector, CGRect, NSView, @escaping @convention(block) (NSString?) -> Void) -> Void
    private typealias Dismiss = @convention(c) (AnyObject, Selector) -> Void

    /// Maps the framework (AppKit links it lazily for its own AutoFill; it is in the shared cache),
    /// off the main thread.
    @concurrent nonisolated static func loadFramework() async {
        // concurrency-allow: @concurrent, never on the main thread; maps one system framework once per process
        _ = dlopen(frameworkPath, RTLD_LAZY)
    }

    /// The system service once ``loadFramework()`` ran, or nil when this macOS lacks it or its
    /// methods changed shape: then no page gets the list, and nothing else changes.
    static func system() -> Self? {
        let showSelector = NSSelectorFromString("displayOTPAutoFillRelativeToRect:ofView:completionHandler:")
        let dismissSelector = NSSelectorFromString("dismissAutoFill")
        let sharedSelector = NSSelectorFromString("sharedPlatformSupport")
        guard let type = NSClassFromString("SPSafariPlatformSupport") as? NSObject.Type, type.responds(to: sharedSelector),
              let shared = type.perform(sharedSelector)?.takeUnretainedValue() as? NSObject,
              let showMethod = class_getInstanceMethod(object_getClass(shared), showSelector),
              let dismissMethod = class_getInstanceMethod(object_getClass(shared), dismissSelector),
              method_getNumberOfArguments(showMethod) == 5, method_getNumberOfArguments(dismissMethod) == 2,
              let encoding = method_getTypeEncoding(showMethod).map({ String(cString: $0) }),
              encoding.hasPrefix("v"), encoding.contains("{CGRect=")
        else {
            log.error("one-time code list: the system AutoFill service is missing; pages get no code list")
            return nil
        }
        let show = unsafeBitCast(method_getImplementation(showMethod), to: Show.self)
        let dismiss = unsafeBitCast(method_getImplementation(dismissMethod), to: Dismiss.self)
        return Self(
            show: { rect, view, picked in
                show(shared, showSelector, rect, view) { code in
                    guard let code = code as String?, !code.isEmpty else { return }
                    // The service answers from its view service's reply; its thread is not documented.
                    MainDelivery().run { picked(code) }
                }
            },
            dismiss: { dismiss(shared, dismissSelector) }
        )
    }
}
