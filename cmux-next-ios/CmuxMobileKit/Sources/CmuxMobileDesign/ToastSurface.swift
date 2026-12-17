#if os(iOS)
import Observation
import SwiftUI

extension View {
    /// Makes a toast, banner or undo bar dismissible the same way everywhere: it follows
    /// the finger (up or sideways for one that entered from the top, down or sideways from
    /// the bottom) and springs back, dismisses past a distance or on a flick (`ToastDismissal`),
    /// and dismisses on a tap unless `tapDismisses` is false (a bar with its own button).
    /// VoiceOver announces `announcement` when it appears and offers a Dismiss action.
    public func cmuxMobileDismissibleToast(entry: ToastDismissal.Entry, announcement: String? = nil, tapDismisses: Bool = true,
                                    onDismiss: @escaping () -> Void) -> some View {
        modifier(ToastDismissModifier(rule: ToastDismissal(entry: entry), announcement: announcement,
                                      tapDismisses: tapDismisses, onDismiss: onDismiss))
    }
}

/// Private on purpose (see `ToastHost` in States.swift): a public modifier body would be
/// serialized into client modules by cross-module optimization.
private struct ToastDismissModifier: ViewModifier {
    let rule: ToastDismissal
    let announcement: String?
    let tapDismisses: Bool
    let onDismiss: () -> Void
    @State private var drag: CGSize = .zero
    @State private var size: CGSize = .zero
    @State private var leaving = false

    func body(content: Content) -> some View {
        dragged(content)
            .accessibilityAction(named: Text("Dismiss", bundle: .module)) { onDismiss() }
            .onAppear {
                guard let announcement else { return }
                AccessibilityNotification.Announcement(announcement).post()
                #if DEBUG
                ToastAnnouncementsBoard.shared?.record(announcement)
                #endif
            }
    }

    @ViewBuilder
    private func dragged(_ content: Content) -> some View {
        let base = content
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
            .offset(rule.offset(for: drag))
            .opacity(leaving ? 0 : 1 - min(0.6, max(abs(rule.offset(for: drag).width), abs(rule.offset(for: drag).height)) / 200))
            .contentShape(.rect)
            .simultaneousGesture(
                DragGesture(minimumDistance: 6)
                    .onChanged { drag = $0.translation }
                    .onEnded { value in
                        if rule.dismisses(translation: value.translation, predictedEnd: value.predictedEndTranslation) {
                            withAnimation(.spring(duration: 0.25, bounce: 0).unlessReduceMotion) {
                                drag = rule.exitOffset(for: value.translation, size: size)
                                leaving = true
                            }
                            onDismiss()
                        } else {
                            withAnimation(.spring(duration: 0.35, bounce: 0.3).unlessReduceMotion) { drag = .zero }
                        }
                    }
            )
        // A tap dismisses, except on a bar with its own button (Undo keeps its tap).
        if tapDismisses {
            base.onTapGesture { onDismiss() }
        } else {
            base
        }
    }
}
#if DEBUG
/// What the toasts asked VoiceOver to say, in order, for a UI test to read
/// (`CMUX_MOBILE_ANNOUNCEMENT_PROBE=1`, DEBUG only): an announcement is posted once when a toast
/// appears, so a toast that stays up must add one entry, not one per redraw.
@MainActor
@Observable
public final class ToastAnnouncementsBoard {
    public static let shared: ToastAnnouncementsBoard? =
        ProcessInfo.processInfo.environment["CMUX_MOBILE_ANNOUNCEMENT_PROBE"] == "1" ? ToastAnnouncementsBoard() : nil

    /// The announcements, joined by " | ".
    public private(set) var text = ""

    func record(_ announcement: String) {
        text = text.isEmpty ? announcement : text + " | " + announcement
    }
}

/// The board as a nearly transparent label (`debug.announcements`), over the app's root.
public struct ToastAnnouncementsProbe: View {
    public init() {}

    public var body: some View {
        if let board = ToastAnnouncementsBoard.shared {
            Text(board.text.isEmpty ? "-" : board.text)
                .lineLimit(1)
                .frame(width: 4, height: 4)
                .clipped()
                .opacity(0.02)
                .allowsHitTesting(false)
                .accessibilityIdentifier("debug.announcements")
                .accessibilityLabel(board.text.isEmpty ? "-" : board.text)
        }
    }
}
#endif
#endif
