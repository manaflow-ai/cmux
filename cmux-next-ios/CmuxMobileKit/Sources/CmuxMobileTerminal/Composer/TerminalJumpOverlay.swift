#if os(iOS)
import CmuxMobileDesign
import SwiftUI
import UIKit

/// The Jump to bottom styles drawn over the rows (`TerminalJumpStyle`): outside the dock's layout,
/// its bottom on the dock's top edge, so it rides the keyboard with the dock and takes no height
/// from the page. Built with the page; showing and hiding are the hosting view's alpha and
/// transform (`JumpOverlayFade`).
struct TerminalJumpOverlay: View {
    let model: TerminalModel
    @AppStorage(CmuxMobilePreferences.Key.terminalJumpToBottom)
    private var enabled = CmuxMobilePreferences.defaultTerminalJumpToBottom
    @AppStorage(TerminalJumpStyle.defaultsKey) private var stored = ""

    var body: some View {
        let style = TerminalJumpStyle(stored: stored)
        let drawn = style.overlay(keyRowShown: !model.chromeHidden, selecting: model.isSelectingText)
        let shows = drawn != nil && JumpToBottomVisibility.showsInTerminal(
            scrolledUp: model.isScrolledUp, isTUI: model.isTUI, enabled: enabled)
        Group {
            // The style's own drawing is kept while hidden: only a change of style builds a view.
            switch drawn ?? (style == .key ? .corner : style) {
            case .corner: TerminalJumpCorner(model: model)
            case .tab: TerminalJumpTab(model: model)
            case .scroller: TerminalJumpScrollerCap(model: model)
            case .flick: TerminalJumpHairline(model: model)
            case .row, .key: Color.clear.frame(width: 0, height: 0)
            }
        }
        .onChange(of: Pose(style: style, shows: shows), initial: true) { _, pose in
            model.controller?.jumpOverlayShows(pose.shows, style: pose.style)
        }
    }

    private struct Pose: Equatable {
        var style: TerminalJumpStyle
        var shows: Bool
    }
}

extension TerminalModel {
    /// Light or dark as the terminal theme is, whatever the dock's glass or the system wears.
    var themeColorScheme: ColorScheme {
        let theme = hostTheme ?? CmuxMobileTerminalThemes.shared.theme(for: hostMacID)
        return (theme?.interfaceStyle ?? CmuxMobileGhosttyApp.interfaceStyle) == .light ? .light : .dark
    }
}

extension View {
    /// The names every style's control shares, whatever it looks like.
    func jumpToBottomAccessibility(_ badge: String?) -> some View {
        accessibilityLabel("Scroll to bottom")
            .accessibilityValue(badge.map { "\($0) new lines" } ?? "")
            .accessibilityIdentifier("terminal.jumpToBottom")
    }
}

/// The new-output count.
struct TerminalJumpCount: View {
    let label: String

    var body: some View {
        Text(label)
            .font(.system(size: 10, weight: .bold).monospacedDigit())
            .foregroundStyle(Color.cmuxMobileOnAccent)
            .padding(.horizontal, 4)
            .frame(minWidth: 16, minHeight: 16)
            .background(Color.cmuxMobileAccent, in: .rect(cornerRadius: 8, style: .continuous))
            .fixedSize()
    }
}

/// 1: a 32 pt circle at the bottom trailing corner (44 pt to touch).
private struct TerminalJumpCorner: View {
    let model: TerminalModel

    var body: some View {
        let badge = model.jumpBadge
        Button { model.scrollToBottom() } label: {
            Image(systemName: "arrow.down")
                .font(.system(size: 14, weight: .semibold))
                .frame(width: 32, height: 32)
                .glassSurface(in: .circle)
                .overlay(alignment: .topTrailing) {
                    // Its accent is for the page it stands on: the dark glass' white pill is lost on a light one.
                    if let badge {
                        TerminalJumpCount(label: badge).offset(x: 5, y: -6)
                            .environment(\.colorScheme, model.themeColorScheme)
                            .transition(.opacity)
                    }
                }
                // The count comes and goes with the button's own fade, never in one frame.
                .animation(.easeOut(duration: 0.14), value: badge == nil)
                .frame(width: 44, height: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .jumpToBottomAccessibility(badge)
        .padding(.trailing, TerminalDockMetrics.horizontalInset - 6)
        .padding(.bottom, 2)
    }
}

/// 3: a 22 pt tab whose foot is the dock's top edge. Touch reaches 44 pt, upward only: the keys
/// under it keep their whole height.
private struct TerminalJumpTab: View {
    let model: TerminalModel

    var body: some View {
        let badge = model.jumpBadge
        Button { model.scrollToBottom() } label: {
            HStack(spacing: 4) {
                Image(systemName: "arrow.down").font(.system(size: 10, weight: .bold))
                Text(badge.map { "\($0) new" } ?? "Bottom")
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
            }
            .padding(.horizontal, 9)
            .frame(height: 22)
            .glassSurface(in: .rect(topLeadingRadius: 9, topTrailingRadius: 9, style: .continuous))
            .frame(minWidth: 44, minHeight: 44, alignment: .bottomTrailing)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .jumpToBottomAccessibility(badge)
        .padding(.trailing, TerminalDockMetrics.horizontalInset)
    }
}

/// 4: the scroll indicator's end cap, against the trailing edge: 16 pt wide, 44 pt to touch.
struct TerminalJumpScrollerCap: View {
    let model: TerminalModel
    static let height: CGFloat = 40

    var body: some View {
        let badge = model.jumpBadge
        Button { model.scrollToBottom() } label: {
            Image(systemName: "chevron.down")
                .font(.system(size: 10, weight: .bold))
                .frame(width: 16, height: Self.height)
                .glassSurface(in: .rect(cornerRadius: 8, style: .continuous))
                .overlay(alignment: .top) {
                    if badge != nil {
                        Circle().fill(Color.cmuxMobileAccent).frame(width: 7, height: 7).offset(y: 5)
                    }
                }
                .padding(.trailing, 2)
                .frame(width: 44, height: 48, alignment: .bottomTrailing)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .jumpToBottomAccessibility(badge)
        .padding(.bottom, 4)
    }
}

/// 5: no button. A 2 pt line on the dock's top edge while scrolled up, solid once new output is
/// below. It takes no touch; VoiceOver finds it as the button.
private struct TerminalJumpHairline: View {
    let model: TerminalModel

    var body: some View {
        let badge = model.jumpBadge
        Capsule()
            .fill(Color.cmuxMobileAccent.opacity(badge == nil ? 0.3 : 0.95))
            .frame(width: 72, height: 2)
            .frame(maxWidth: .infinity)
            .environment(\.colorScheme, model.themeColorScheme)
            .allowsHitTesting(false)
            .accessibilityElement()
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { model.scrollToBottom() }
            .jumpToBottomAccessibility(badge)
    }
}

/// 2: the key row's trailing pinned key. At the newest rows it is Customize Keys; scrolled up
/// (style `key`) it is Jump to bottom, at the same place and size, so no key moves. It is its own
/// view: only it reads the scroll state, never the key row's body.
struct KeyBarTrailingKey: View {
    let model: TerminalModel
    let customize: () -> Void
    @AppStorage(CmuxMobilePreferences.Key.terminalJumpToBottom)
    private var enabled = CmuxMobilePreferences.defaultTerminalJumpToBottom
    @AppStorage(TerminalJumpStyle.defaultsKey) private var stored = ""

    var body: some View {
        let jumps = TerminalJumpStyle(stored: stored) == .key && JumpToBottomVisibility.showsInTerminal(
            scrolledUp: model.isScrolledUp, isTUI: model.isTUI, enabled: enabled)
        if jumps {
            let badge = model.jumpBadge
            Button { model.scrollToBottom() } label: {
                Image(systemName: "arrow.down")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(badge == nil ? Color.primary : Color.cmuxMobileOnAccent)
            }
            // New output fills the key with the accent, as an armed modifier does.
            .buttonStyle(KeyCapStyle(armed: badge != nil, width: TerminalDockMetrics.minKeyWidth))
            .keyGlass()
            .jumpToBottomAccessibility(badge)
            .transition(.opacity)
        } else {
            KeyBarCustomizeKey(action: customize)
        }
    }
}
#endif
