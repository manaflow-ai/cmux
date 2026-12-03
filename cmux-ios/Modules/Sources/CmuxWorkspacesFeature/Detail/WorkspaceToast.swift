import CmuxDesignSystem
import SwiftUI

/// How a toast follows the finger and when a drag dismisses it. A toast leaves the way it came:
/// one that entered from the top goes up or sideways, one that entered from the bottom goes down
/// or sideways. Pulling the other way rubber-bands.
struct ToastDismissal: Equatable, Sendable {
    enum Entry: Sendable, Equatable { case top, bottom }

    var entry: Entry
    /// Distance past which a release dismisses.
    var distance: CGFloat = 40
    /// A flick whose predicted end passes this dismisses even if the finger moved less.
    var predictedDistance: CGFloat = 110
    /// The pull against the exit direction follows the finger at this fraction.
    var resistance: CGFloat = 0.2

    /// Vertical motion toward the exit (up for a top toast, down for a bottom one) is positive.
    private func outward(_ dy: CGFloat) -> CGFloat { entry == .top ? -dy : dy }

    /// Where the toast is drawn for a finger translation.
    func offset(for translation: CGSize) -> CGSize {
        let out = outward(translation.height)
        let dy = out >= 0 ? translation.height : translation.height * resistance
        // Sideways only once the drag is mostly sideways, so a vertical flick stays straight.
        let dx = abs(translation.width) > abs(translation.height) ? translation.width : translation.width * resistance
        return CGSize(width: dx, height: dy)
    }

    /// Whether a release dismisses.
    func dismisses(translation: CGSize, predictedEnd: CGSize) -> Bool {
        if outward(translation.height) >= distance || abs(translation.width) >= distance * 1.5 { return true }
        return outward(predictedEnd.height) >= predictedDistance || abs(predictedEnd.width) >= predictedDistance * 1.5
    }

    /// Where the toast animates to when dismissed by a drag (off in the drag's direction).
    func exitOffset(for translation: CGSize, size: CGSize) -> CGSize {
        if abs(translation.width) > abs(outward(translation.height)) {
            return CGSize(width: (translation.width >= 0 ? 1 : -1) * (size.width + 40), height: translation.height)
        }
        return CGSize(width: translation.width, height: (entry == .top ? -1 : 1) * (size.height + 80))
    }
}

/// Where a workspace toast sits, by the screen's chrome.
///
/// - A tab's page: at the top, under the status bar, where the keyboard never reaches.
/// - The tab grid: its header (Back, the title, More) is at the top and every card has a close
///   button at its top corner, so the toast goes at the bottom, just above the grid's bottom
///   controls (New Tab, the tab count, Done). The grid has no keyboard.
struct ToastPlacement: Equatable, Sendable {
    enum Screen: Sendable, Equatable { case page, grid }

    var screen: Screen
    /// Height of the grid's bottom controls above the bottom safe area.
    var gridControls: CGFloat = 56
    var gap: CGFloat = Spacing.s

    /// The edge the toast enters from (and leaves by, with a swipe).
    var entry: ToastDismissal.Entry { screen == .page ? .top : .bottom }
    var alignment: Alignment { screen == .page ? .top : .bottom }
    var edge: Edge.Set { screen == .page ? .top : .bottom }

    /// Distance from the top safe area (page) or the bottom safe area (grid) to the toast.
    var inset: CGFloat { screen == .page ? gap : gridControls + gap }
}

/// Makes a toast dismissible: it follows the finger and springs back, leaves past a distance or on
/// a flick (`ToastDismissal`), and leaves on a tap. VoiceOver reads `announcement` when it appears
/// and offers a Dismiss action.
private struct ToastDismissModifier: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let rule: ToastDismissal
    let announcement: String
    let onDismiss: @MainActor () -> Void
    @State private var drag: CGSize = .zero
    @State private var size: CGSize = .zero
    @State private var leaving = false

    func body(content: Content) -> some View {
        let offset = rule.offset(for: drag)
        content
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
            .offset(offset)
            .opacity(leaving ? 0 : 1 - min(0.6, max(abs(offset.width), abs(offset.height)) / 200))
            .contentShape(.rect)
            .simultaneousGesture(
                DragGesture(minimumDistance: 6)
                    .onChanged { drag = $0.translation }
                    .onEnded { value in
                        if rule.dismisses(translation: value.translation, predictedEnd: value.predictedEndTranslation) {
                            withAnimation(Motion.resolved(Motion.snap, reduceMotion: reduceMotion)) {
                                drag = rule.exitOffset(for: value.translation, size: size)
                                leaving = true
                            }
                            onDismiss()
                        } else {
                            withAnimation(Motion.resolved(Motion.springBack, reduceMotion: reduceMotion)) { drag = .zero }
                        }
                    }
            )
            .onTapGesture { onDismiss() }
            .accessibilityAction(named: Text("Dismiss")) { onDismiss() }
            .onAppear { AccessibilityNotification.Announcement(announcement).post() }
    }
}

/// One short line that something did not work, on glass.
struct ToastLine: View {
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
            Image(systemName: "exclamationmark.circle").accessibilityHidden(true)
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
        .font(Typeface.meta.weight(.semibold))
        .foregroundStyle(Palette.label)
        .multilineTextAlignment(.leading)
        .padding(.horizontal, Spacing.l)
        .padding(.vertical, 10)
        .frame(minHeight: 40)
        .glassEffect(.regular, in: .rect(cornerRadius: Radius.card, style: .continuous))
        .dynamicTypeSize(...DynamicTypeSize.accessibility3)
        .accessibilityElement(children: .combine)
    }
}

/// The workspace's toast: "Opening a terminal…" while the Mac makes a tab, else the line about a
/// tab that could not be opened, closed or changed.
struct WorkspaceToast: View {
    /// The new-tab menu's title of the tab being opened, or nil.
    let opening: String?
    let text: String?
    let placement: ToastPlacement
    let dismiss: @MainActor () -> Void

    var body: some View {
        ZStack(alignment: placement.alignment) {
            if let opening {
                // A tab on its way: the grid keeps its cards until the Mac lists it.
                HStack(spacing: Spacing.s) {
                    Spinner(size: 16, tint: Palette.label)
                    Text(NewTabOption.openingText(opening))
                }
                .font(Typeface.meta.weight(.semibold))
                .foregroundStyle(Palette.label)
                .padding(.horizontal, Spacing.l)
                .frame(minHeight: 40)
                .glassEffect(.regular, in: .capsule)
                .dynamicTypeSize(...DynamicTypeSize.accessibility3)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.updatesFrequently)
                .padding(placement.edge, placement.inset)
                .transition(.opacity)
            } else if let text {
                ToastLine(text: text)
                    .modifier(ToastDismissModifier(rule: ToastDismissal(entry: placement.entry), announcement: text, onDismiss: dismiss))
                    .padding(.horizontal, Spacing.xl)
                    .padding(placement.edge, placement.inset)
                    .transition(.opacity.combined(with: .offset(y: placement.screen == .grid ? 12 : -12)))
                    .id(text)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: placement.alignment)
        .motion(Motion.snappy, value: text)
        .motion(Motion.snappy, value: opening)
        .motion(Motion.snappy, value: placement)
    }
}

/// The same line on a page pushed over the tabs (the workspace's own toast is under that page).
struct PageToast: View {
    let text: String?

    var body: some View {
        ZStack {
            if let text {
                ToastLine(text: text)
                    .padding(.horizontal, Spacing.xl)
                    .padding(.bottom, Spacing.xxl)
                    .transition(.opacity)
                    .id(text)
            }
        }
        .motion(Motion.snappy, value: text)
    }
}
