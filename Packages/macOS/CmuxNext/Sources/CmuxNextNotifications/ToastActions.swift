package import AppKit
package import CmuxNextActions
package import CmuxNextDesign
import CmuxNextDaemonService

/// The toasts' own actions (Lawrence 2026-11-12):
/// - `toasts.showHidden` (Settings > Notifications, the palette): every toast kind hidden with a toast's
///   Don't Show Again shows again.
/// - `debug.toastTuning` (DEV and NIGHTLY, `isDebugOnly`): the toast tuning tool. Debug Settings opens on
///   its Toasts section (duration, glass, padding, motion) and the active window shows sample toasts, one of
///   each shape; a knob moved there shows on the next sample (run it again to replay them). Debug Settings'
///   "Copy changed values as JSON" hands the tuned values over to bake in as the defaults.
/// - `debug.toastPlayground` (DEV and NIGHTLY, `isDebugOnly`; Lawrence 2026-11-13): the Toast Playground
///   (``CmuxToastPlaygroundWindow``), every toast style with every kind of toast in light and dark, where
///   the person fires a style as real toasts and picks the style of every toast and prompt.
/// - `debug.keycapPlayground` (DEV and NIGHTLY, `isDebugOnly`; Lawrence 2026-11-16): the Keycap Playground
///   (``CmuxKeycapPlaygroundWindow``), every dialog keycap style on a real dialog card's buttons, light and dark.
/// - `debug.tooltipGallery` (DEV and NIGHTLY, `isDebugOnly`; Lawrence 2026-11-20): the Tooltip Gallery
///   (``TooltipGalleryWindow``), every tooltip state on the real tooltip surface in light, dark and an accent theme.
///
/// The app injects how Debug Settings opens and which window is active:
///
/// ```swift
/// ToastActions(openTuning: { focus in try debugSettings.show(selection: .section("toasts"), focus: focus) },
///              window: { windows.active?.window }, themeColors: { themes.catalog.colors }).bind(into: registry)
/// ```
@MainActor
package struct ToastActions {
    private let openTuning: @MainActor (_ focus: Bool) throws -> Void
    private let window: @MainActor () -> NSWindow?
    private let center: CmuxToastCenter
    private let themeColors: @MainActor () -> [String: ThemeFileColors]
    private let cards: [CmuxToastPlaygroundCard]
    private let shortcutHints: (@MainActor () -> Bool)?

    /// - Parameter openTuning: Opens Debug Settings on its Toasts section; `focus` is the run's
    ///   `allowsViewChange`. Throws an ``ActionFailure`` when this build has no developer tools.
    /// - Parameter window: The window the sample toasts show in; nil shows none.
    /// - Parameter themeColors: Every theme file's colors by name (the app's theme catalog), for the
    ///   playground's light and dark sheets; read when it opens.
    /// - Parameter center: The toasts' center (the app's shared one).
    /// - Parameter cards: Sidebar cards the playground shows for real (the one-time GitHub star ask).
    /// - Parameter shortcutHints: Whether a person's menu, button or palette run shows the action's key
    ///   (``ShortcutHints``, Show Feature Tips); nil shows none.
    package init(openTuning: @escaping @MainActor (_ focus: Bool) throws -> Void,
                 window: @escaping @MainActor () -> NSWindow?,
                 themeColors: @escaping @MainActor () -> [String: ThemeFileColors] = { [:] }, center: CmuxToastCenter = .shared,
                 cards: [CmuxToastPlaygroundCard] = [], shortcutHints: (@MainActor () -> Bool)? = nil) {
        self.cards = cards
        self.shortcutHints = shortcutHints
        self.openTuning = openTuning
        self.window = window
        self.themeColors = themeColors
        self.center = center
    }

    /// Binds the actions in `registry`.
    package func bind(into registry: ActionRegistry) {
        let center = center, openTuning = openTuning, window = window, themeColors = themeColors
        if let shortcutHints { ShortcutHints.install(in: registry, enabled: shortcutHints, window: window, center: center) }
        let keycaps = CmuxKeycapPlaygroundWindow()
        let tooltips = TooltipGalleryWindow()
        let toolMarks = ToolMarkGalleryWindow()
        // The Toast Playground opens the Keycap Playground, the Tooltip Gallery and the Tool Icon Gallery too (the last
        // has no palette action): its buttons work before the
        // pinned app FFI has `debug.keycapPlayground` and `debug.tooltipGallery` (the palette shows them after a re-pin).
        let playground = CmuxToastPlaygroundWindow(center: center, window: window, cards: cards, openKeycaps: {
            keycaps.show(themes: CmuxToastPlaygroundThemes(colors: themeColors()))
        }, openTooltips: {
            tooltips.show(themes: CmuxToastPlaygroundThemes(colors: themeColors()))
        }, openToolMarks: {
            toolMarks.show()
        })
        registry.bindEffect("debug.toastPlayground", effect: { _ in
            playground.show(themes: CmuxToastPlaygroundThemes(colors: themeColors()))
            return .done
        })
        registry.bindEffect("debug.keycapPlayground", effect: { _ in
            keycaps.show(themes: CmuxToastPlaygroundThemes(colors: themeColors()))
            return .done
        })
        registry.bindEffect("debug.tooltipGallery", effect: { _ in
            tooltips.show(themes: CmuxToastPlaygroundThemes(colors: themeColors()))
            return .done
        })
        registry.bindEffect("toasts.showHidden", effect: { _ in
            center.neverShow.showAll()
            return .done
        })
        registry.bindEffect("debug.toastTuning", effect: { invocation in
            do {
                try openTuning(invocation.allowsViewChange)
            } catch {
                return .refused((error as? ActionFailure)?.message ?? String(describing: error))
            }
            if let window = window() { Self.showSamples(in: window, center: center) }
            return .done
        })
    }

    /// One toast of each shape: a notice (Don't Show Again), an Undo and a long, wrapping message with
    /// Details. English developer text, as every Debug Settings sample is.
    static func showSamples(in window: NSWindow, center: CmuxToastCenter) {
        center.show(CmuxToast(id: "debug.toastTuning.notice", message: "Copied the link to “Release notes”"), in: window)
        center.show(CmuxToast(id: "debug.toastTuning.undo", message: "Closed “zsh”", action: .undo()), in: window)
        center.show(CmuxToast(id: "debug.toastTuning.details",
                              message: "Couldn’t save “notes.md” because the disk is full. Free some space and try again.",
                              detail: "fs.no_space: write(2) returned ENOSPC", action: .details("Details")), in: window)
    }
}
