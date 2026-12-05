import AppKit
import CmuxNextDesign

/// A failure the Screenshots pane tells in words (a drop or a rename that did not happen): the app's own
/// dialog (``CmuxDialogCenter``), as every prompt, on the pane's window (the app when it has none), with OK.
@MainActor
enum ScreenshotsNotice {
    static func show(_ title: String, detail: String? = nil, in window: NSWindow?) {
        let spec = CmuxDialogSpec(usesTransientMaterial: true, title: title, lines: detail.map { [$0] } ?? [],
                                  buttons: [.ok()], identifier: "cmux.dialog.screenshots.notice")
        CmuxDialogCenter.shared.present(spec, in: window.map(CmuxDialogScope.window) ?? .app) { _ in }
    }
}
