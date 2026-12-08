public import AppKit
import CmuxNextCompat

extension NSSavePanel {
    /// `beginSheetModal(for:completionHandler:)` that also ends, with cancel, when `window` closes under the sheet.
    ///
    /// AppKit never ends a sheet whose window closes while it shows (a `window.open` popup that closes, by its page or
    /// its close button, while its page's file chooser is up): the handler never runs, so the chooser is never
    /// answered, and the panel, ordered out with that window, looks free (not visible, no sheet parent) while it is
    /// still in that sheet's session. Handed out again (``MadeAheadOpenPanel``) its Cancel ran the old handler, and
    /// the new chooser was never answered (other-Mac run on 6e420b7b: after one such popup every later chooser of the
    /// app failed). Here the sheet ends as its window starts to close: the panel cancels, `completionHandler` runs
    /// with `.cancel`, and the panel is free again. `completionHandler` runs once.
    ///
    /// - Parameter stuck: runs when the window closed and neither the panel's cancel nor `endSheet` ended the sheet
    ///   (the handler then ran with `.cancel` all the same): the panel is still caught in that sheet, so the caller
    ///   must never show it again.
    public func beginSheet(endingWith window: NSWindow,
                           completionHandler: @escaping @MainActor (NSApplication.ModalResponse) -> Void,
                           stuck: @escaping @MainActor () -> Void = {}) {
        SheetEndingWithWindow.begin(self, on: window, completionHandler: completionHandler, stuck: stuck)
    }
}

/// The three things a sheet that ends with its window asks of its panel: `NSSavePanel`'s own, or a test's stand-in
/// (a test host cannot make a real panel without its view service, `MadeAheadPanelStoreTests`).
@MainActor
protocol SheetEndingWithWindowPanel: AnyObject {
    /// Shows the sheet on `window`; `answer` runs when it ends.
    func showSheet(over window: NSWindow, answer: @escaping @MainActor (NSApplication.ModalResponse) -> Void)
    /// The panel's Cancel.
    func cancelShownSheet()
    /// Ends the sheet on `window` with cancel.
    func endShownSheet(in window: NSWindow)
}

extension NSSavePanel: SheetEndingWithWindowPanel {
    func showSheet(over window: NSWindow, answer: @escaping @MainActor (NSApplication.ModalResponse) -> Void) {
        beginSheetModal(for: window) { response in answer(response) }
    }

    func cancelShownSheet() { cancel(nil) }

    func endShownSheet(in window: NSWindow) { window.endSheet(self, returnCode: .cancel) }
}

extension NSPanel {
    /// Shows this panel as a sheet on `window` and ends it automatically when `window` closes.
    public func beginCustomSheet(endingWith window: NSWindow, onEnd: @escaping @MainActor () -> Void = {}) {
        SheetEndingWithWindow.begin(CustomSheetPanelAdapter(panel: self), on: window, completionHandler: { _ in onEnd() }, stuck: {})
    }
}

@MainActor
private final class CustomSheetPanelAdapter: SheetEndingWithWindowPanel {
    private let panel: NSPanel

    init(panel: NSPanel) { self.panel = panel }

    func showSheet(over window: NSWindow, answer: @escaping @MainActor (NSApplication.ModalResponse) -> Void) {
        window.beginSheet(panel) { response in answer(response) }
    }

    func cancelShownSheet() { panel.cancelOperation(nil) }

    func endShownSheet(in window: NSWindow) { window.endSheet(panel, returnCode: .cancel) }
}

/// ``NSSavePanel/beginSheet(endingWith:completionHandler:stuck:)`` for any ``SheetEndingWithWindowPanel``.
@MainActor
enum SheetEndingWithWindow {
    static func begin<Panel: SheetEndingWithWindowPanel>(
        _ panel: Panel, on window: NSWindow,
        completionHandler: @escaping @MainActor (NSApplication.ModalResponse) -> Void,
        stuck: @escaping @MainActor () -> Void
    ) {
        let sheet = SheetWithWindow(completionHandler)
        // `close()` posts it on the main thread, before the window and its sheet order out: delivered in that call.
        sheet.observer = MainActorObservation(NSWindow.willCloseNotification, object: window, atOnce: true,
                                              read: { _ in }) { [weak panel, weak window] _ in
            guard !sheet.answered else { return }
            panel?.cancelShownSheet()
            if !sheet.answered, let panel, let window { panel.endShownSheet(in: window) }
            guard !sheet.answered else { return }
            sheet.answer(.cancel)
            stuck()
        }
        panel.showSheet(over: window) { response in sheet.answer(response) }
    }
}

/// One sheet's handler, run once, and its window's close observer.
@MainActor
private final class SheetWithWindow {
    private var handler: (@MainActor (NSApplication.ModalResponse) -> Void)?
    var observer: MainActorObservation?
    var answered: Bool { handler == nil }

    init(_ handler: @escaping @MainActor (NSApplication.ModalResponse) -> Void) { self.handler = handler }

    func answer(_ response: NSApplication.ModalResponse) {
        observer?.cancel()
        observer = nil
        let handler = handler
        self.handler = nil
        handler?(response)
    }
}
