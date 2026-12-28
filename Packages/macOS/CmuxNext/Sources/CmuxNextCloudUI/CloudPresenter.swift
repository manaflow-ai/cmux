import AppKit
import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextCloud
import CmuxNextCloudUI
import CmuxNextDesign
import CmuxNextPages
import os

/// Cloud results as toasts and Cloud questions as cmux dialogs, on the
/// active window (Lawrence 2026-10-07: results are toasts, never dialogs);
/// with no window a result is only logged and a question answers cancel.
enum CloudPresenter {
    static let resultToastID = "cloud-result"
    /// A failure's own toast: a later success replaces the last success, never the failure.
    static let failureToastID = "cloud-result.failure"

    /// Shows a result as a toast: the title and the body's first line (the
    /// whole body when it is one short line). `copyable` text gets a Copy
    /// action that copies the whole body, and the toast stays 12 s; a `failed` one has its own id.
    static func show(_ title: String, _ body: String, copyable: Bool = false, failed: Bool = false, in window: NSWindow?) {
        let message = body.isEmpty ? title : CloudStrings.result(title, summary(body))
        present(CmuxToast(id: failed ? failureToastID : resultToastID, message: message, action: copyable ? CmuxToast.Action(title: CloudStrings.copy) : nil,
                          duration: .seconds(copyable ? 12 : 6)), title: title, copying: body, in: window)
    }

    /// Shows a report as a toast: the title and `summary`, with a Copy
    /// details action that copies `details` (the raw report) and only on a
    /// click; the toast stays 12 s.
    static func show(_ title: String, summary: String, details: String, in window: NSWindow?) {
        present(CmuxToast(id: resultToastID, message: CloudStrings.result(title, summary),
                          action: CmuxToast.Action(title: CloudStrings.copyDetails), duration: .seconds(12)), title: title, copying: details, in: window)
    }

    /// Shows `toast` in `window` (its action copies `text`); with no window it is only logged.
    private static func present(_ toast: CmuxToast, title: String, copying text: String, in window: NSWindow?) {
        guard let window else { return Logger(subsystem: "com.cmuxterm.app.next", category: "cloud").info("cloud result with no window: \(title, privacy: .public)") }
        CmuxToastCenter.shared.show(toast, in: window).onAction = { copy(text) }
    }

    /// One short line: the body itself, else its first non-empty line with "…".
    nonisolated static func summary(_ body: String, limit: Int = 120) -> String {
        var first: Substring?, hasSecond = false, i = body.startIndex
        while i < body.endIndex {
            var lineEnd = i; while lineEnd < body.endIndex, !body[lineEnd].isNewline { lineEnd = body.index(after: lineEnd) }
            var s = i; while s < lineEnd, body[s].isWhitespace { s = body.index(after: s) }
            var e = lineEnd; while e > s { let p = body.index(before: e); if !body[p].isWhitespace { break }; e = p }
            if s < e { if first == nil { first = body[s..<e] } else { hasSecond = true; break } }
            i = lineEnd < body.endIndex ? body.index(after: lineEnd) : body.endIndex
        }
        return first.map { !hasSecond && $0.count <= limit ? String($0) : String($0.prefix(limit)) + "…" } ?? body
    }

    /// An error, copyable (the whole text goes to the clipboard on Copy).
    static func failure(_ error: any Error, in window: NSWindow?) {
        show(CloudStrings.failedTitle, CloudStrings.errorText(error), copyable: true, failed: true, in: window)
    }

    /// The money confirmation of a machine create: only the person answers
    /// it (`DebugDialog.userOnly`), so automation can never approve a spend.
    static let createConfirmIdentifier = "cmux.dialog.cloud.createConfirm"
    /// The confirmation of an environment build (a spend) or delete: only the person answers it.
    static let environmentConfirmIdentifier = "cmux.dialog.cloud.environmentConfirm"

    /// Asks a yes/no question; `done(true)` only for a click on `button`.
    static func confirm(_ title: String, _ body: String, button: String, identifier: String = "cmux.dialog.cloud.confirm",
                        in window: NSWindow?, done: @escaping (Bool) -> Void) {
        present(confirmSpec(title, body, button: button, identifier: identifier), in: window) { answer in done(answer?.button == "confirm") }
    }

    /// The yes/no question ``confirm(_:_:button:identifier:in:done:)`` shows; its yes button's id is `confirm`.
    static func confirmSpec(_ title: String, _ body: String, button: String, identifier: String) -> CmuxDialogSpec {
        CmuxDialogSpec(title: title, lines: [body], buttons: [.cancel(CloudStrings.cancel), CmuxDialogButton(id: "confirm", title: button, role: .default)],
                       identifier: identifier)
    }

    static func planOfferSpec(_ message: String?, plan: String) -> CmuxDialogSpec {
        let pro = plan == "pro"
        return confirmSpec(pro ? CloudStrings.proRequiredTitle : CloudStrings.upgradeTitle,
                           message ?? (pro ? CloudStrings.proRequiredBody : CloudStrings.upgradeRequired),
                           button: pro ? CloudStrings.proRequiredUpgrade : CloudStrings.upgradeButton,
                           identifier: "cmux.dialog.cloud.proRequired")
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// nil when there is no window to ask in.
    private static func present(_ spec: CmuxDialogSpec, in window: NSWindow?, done: @escaping (CmuxDialogAnswer?) -> Void) {
        guard let window else { return done(nil) }
        CmuxDialogCenter.shared.present(spec, in: .window(window)) { done($0) }
    }
}
