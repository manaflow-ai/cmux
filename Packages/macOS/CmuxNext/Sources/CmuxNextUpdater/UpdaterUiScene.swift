#if DEBUG
public import Foundation
import Observation

/// DEBUG ONLY: the UI shell's Updater scene (Prototypes/UiLayerHost `cmux-ui-updater --shoot DIR --scene update-sheet
/// [--variant V]`, goal auto-ui-preview-under-60s). It presents the real update sheet (``UpdateSheetController``, a
/// standalone floating panel) over a fixed ``UpdateSheetContent`` per state, so a push to CmuxNextUpdater (the sheet,
/// its strings, its buttons) gets a before and after without the app or Sparkle.
@MainActor
public enum UpdaterUiScene {
    /// The sheet states it draws, one per `--variant`.
    public static let variants = ["available", "up-to-date", "downloading", "failed", "needs-newer-macos"]

    /// Presents the sheet for `variant` and returns what the caller keeps alive for the shot.
    public static func show(_ variant: String) -> [AnyObject] {
        let source = FixedUpdateSheetSource(content: content(variant))
        let controller = UpdateSheetController(source: source)
        controller.present(in: nil)
        return [source, controller]
    }

    static func content(_ variant: String) -> UpdateSheetContent {
        let notes = URL(string: "https://cmux.com/changelog")
        switch variant {
        case "up-to-date":
            return UpdateSheetContent(symbol: "checkmark.circle", title: UpdaterStrings.upToDate,
                                      detail: UpdaterStrings.onChannel("1.42.0", "4200", UpdaterStrings.channel(.stable)),
                                      buttons: [.done])
        case "downloading":
            return UpdateSheetContent(symbol: "arrow.down.circle", title: UpdaterStrings.downloading,
                                      progress: .fraction(0.42), buttons: [.cancel])
        case "failed":
            return UpdateSheetContent(symbol: "exclamationmark.triangle", title: UpdaterStrings.updateFailed,
                                      detail: "The update could not be verified.",
                                      buttons: [.done, .retry] + (notes.map { [.downloadManually($0)] } ?? []))
        case "needs-newer-macos":
            return UpdateSheetContent.requiresNewerSystem(
                AppcastItem(version: "4300", displayVersion: "1.43.0", releaseNotesURL: notes),
                required: SystemVersion(major: 27), system: SystemVersion(major: 26, minor: 2))
        default:
            return UpdateSheetContent(symbol: "arrow.down.circle", title: UpdaterStrings.available("1.43.0"),
                                      detail: UpdaterStrings.currentVersion("1.42.0", "4200"),
                                      link: notes.map(UpdateSheetButton.releaseNotes), buttons: [.later, .update])
        }
    }
}

/// A sheet source that always shows one content and ignores its buttons.
@MainActor
@Observable
final class FixedUpdateSheetSource: UpdateSheetSource {
    let content: UpdateSheetContent?

    init(content: UpdateSheetContent) {
        self.content = content
    }

    func perform(_ button: UpdateSheetButton) {}
}
#endif
