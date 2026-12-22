#if os(iOS)
import CmuxMobileDesign
import SwiftUI
import UIKit

/// The terminal's Jump to bottom pill: the top row of the bottom stack, above
/// the key row and below the terminal's last drawn row (CMUX-10). It takes
/// part in the stack's layout, so the page's rows end above it instead of
/// under it (a floating button hid the end of the lines: Codex QA F3), and it
/// no longer sits between the key row and the composer. Centered, shown only
/// while scrolled up in scroll mode, never for a TUI, and removable in
/// Settings > Terminal. Hidden, the stack gives it no row.
struct TerminalJumpToBottomRow: View {
    @Bindable var model: TerminalModel
    @AppStorage(CmuxMobilePreferences.Key.terminalJumpToBottom)
    private var jumpToBottomEnabled = CmuxMobilePreferences.defaultTerminalJumpToBottom

    @AppStorage(TerminalJumpStyle.defaultsKey) private var stored = ""

    /// Only the `row` style takes a row; the others are `TerminalJumpOverlay` and `KeyBarTrailingKey`.
    private var showsJumpToBottom: Bool {
        TerminalJumpStyle(stored: stored) == .row && JumpToBottomVisibility.showsInTerminal(scrolledUp: model.isScrolledUp, isTUI: model.isTUI, enabled: jumpToBottomEnabled)
    }

    var body: some View {
        let shows = showsJumpToBottom
        // Built with the page, at its own size, and never changed after:
        // showing and hiding are the hosting view's alpha and transform
        // (`JumpPillRise`) and the row the stack gives it
        // (`TerminalViewController.jumpRowShows`). Inserted when it showed,
        // the pill's glyph, text and glass were built and laid out for the
        // first time on a frame in the middle of the drag that brought it:
        // 36 to 46 ms of the main thread on an iPhone at 120 Hz. Kept in the
        // tree but transparent (`opacity(0)`) or 0 pt tall it cost the same:
        // SwiftUI builds none of that for content it does not draw.
        Button {
            model.scrollToBottom()
        } label: {
            Label("Jump to bottom", systemImage: "arrow.down")
                .font(.footnote.weight(.semibold))
                .padding(.horizontal, 12)
                .frame(height: 28)
                .glassSurface(in: .rect(cornerRadius: KeyRowGlass.cornerRadius, style: .continuous))
        }
        .buttonStyle(.cmuxPressFill)
        .accessibilityLabel("Scroll to bottom")
        .accessibilityIdentifier("terminal.jumpToBottom")
        .padding(.bottom, TerminalDockMetrics.keyRowGap)
        .frame(maxWidth: .infinity, alignment: .center)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
            model.controller?.jumpRowHeightChanged(height)
        }
        .onChange(of: shows, initial: true) { _, shows in
            model.controller?.jumpRowShows(shows)
        }
    }
}

/// The pill's entrance, on its hosting view: it rises out of the key row, up
/// 14 pt from 92 % (scaled about its bottom edge) and transparent, on the
/// spring of `Animation.cmuxMobileSnappy` (0.35 s, bounce 0.12). Gone at
/// once when following starts (a Jump to bottom tap: qa11 wt-fling-c, the
/// row still drawn after the page reached the bottom). Reduce Motion: no
/// animation. Hidden, the view takes no touch and holds no accessibility
/// element.
@MainActor
enum JumpPillRise {
    static func set(_ pill: UIView, shown: Bool) {
        pill.isUserInteractionEnabled = shown
        pill.accessibilityElementsHidden = !shown
        pill.layer.removeAllAnimations()
        let hiddenAlpha: CGFloat = 0
        guard shown, !UIAccessibility.isReduceMotionEnabled else {
            pill.alpha = shown ? 1 : hiddenAlpha
            pill.transform = .identity
            return
        }
        pill.alpha = hiddenAlpha
        pill.transform = CGAffineTransform(a: 0.92, b: 0, c: 0, d: 0.92, tx: 0, ty: 14 + pill.bounds.height * 0.04)
        UIView.animate(springDuration: 0.35, bounce: 0.12, initialSpringVelocity: 0, delay: 0, options: [.allowUserInteraction]) {
            pill.alpha = 1
            pill.transform = .identity
        }
    }
}

/// The overlay styles' way in and out (`TerminalJumpOverlay`), on their hosting view: they start on
/// the frame the page leaves or reaches the newest rows, and are quick (0.18 s in, 0.14 s out). From
/// wherever the view is, so a reader who turns back mid-way never sees it blink. Touch follows
/// `shown` at once: a control on its way out takes none. Reduce Motion: the fade alone.
@MainActor
enum JumpOverlayFade {
    static func set(_ overlay: UIView, shown: Bool, animated: Bool = true) {
        overlay.isUserInteractionEnabled = shown
        overlay.accessibilityElementsHidden = !shown
        // Smaller toward the corner it sits in, not its middle.
        let small = CGAffineTransform(translationX: overlay.bounds.width * 0.1, y: overlay.bounds.height * 0.1)
            .scaledBy(x: 0.8, y: 0.8)
        let pose = {
            overlay.alpha = shown ? 1 : 0
            overlay.transform = shown || UIAccessibility.isReduceMotionEnabled ? .identity : small
        }
        guard animated else { return pose() }
        UIView.animate(withDuration: shown ? 0.18 : 0.14, delay: 0,
                       options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseOut], animations: pose)
    }
}
#endif
