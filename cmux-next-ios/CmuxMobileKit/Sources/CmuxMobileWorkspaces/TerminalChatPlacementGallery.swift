#if DEBUG && os(iOS)
import SwiftUI

/// Where a Claude Code or Codex tab's Show Chat / Show Terminal control sits (Leo, 2026-11-18:
/// "I fucking hate the toggle placement ... you kind of just slapped it on the top ... somewhere
/// in the vicinity kind of makes sense ... I don't know if you want it shown all the time").
/// `-cmux-mobile-recovery-gallery terminalchatplacement` draws each variant over a terminal page,
/// with the bar expanded and collapsed (scrolled):
/// - A (picked, `terminalChatTitleAction`): the other face's glyph in the pill's trailing end,
///   beside Fit to Phone, which keeps the end slot (Leo asked for it on its own: one tap away).
///   Part of the bar, so both fold away with it on scroll.
/// - A0: the toggle alone in the end slot, Fit to Phone moved to the page menu (rejected: it put
///   Fit to Phone two taps away).
/// - B: the page menu's row only (what shipped after #44819): nothing on screen, two taps.
/// - C: #43111's floating glass capsule under the bar, both faces, always shown (the one Leo
///   saw and disliked).
/// - D: the pill's subtitle names the face with a chevron; a tap on it picks the other.
public struct TerminalChatPlacementGallery: View {
    public init() {}

    enum Variant: String, CaseIterable {
        case a, a0, b, c, d

        var title: String {
            switch self {
            case .a: "A (picked): beside Fit to Phone, folds with the bar"
            case .a0: "A0: in Fit to Phone's slot (rejected)"
            case .b: "B: page menu row only (before)"
            case .c: "C: floating capsule, always shown (#43111)"
            case .d: "D: subtitle names the face"
            }
        }
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                ForEach(Variant.allCases, id: \.self) { variant in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(variant.title).font(.headline)
                        HStack(alignment: .top, spacing: 10) {
                            phone(variant, collapsed: false)
                            phone(variant, collapsed: true)
                        }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("terminalChatPlacement.\(variant.rawValue)")
                }
            }
            .padding(16)
        }
        .background(Color(white: 0.12).ignoresSafeArea())
        .preferredColorScheme(.dark)
    }

    private func phone(_ variant: Variant, collapsed: Bool) -> some View {
        ZStack(alignment: .top) {
            terminalText
            VStack(spacing: 6) {
                bar(variant, collapsed: collapsed)
                if variant == .c {
                    floatingCapsule.frame(maxWidth: .infinity, alignment: .trailing)
                }
                if variant == .b, !collapsed {
                    menu.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, 8)
            .padding(.top, 8)
        }
        .frame(width: 172, height: 200)
        .background(Color.black)
        .clipShape(.rect(cornerRadius: 18))
        .overlay(alignment: .bottom) {
            Text(collapsed ? "scrolled" : "resting").font(.caption2).foregroundStyle(.secondary).padding(4)
        }
    }

    @ViewBuilder private func bar(_ variant: Variant, collapsed: Bool) -> some View {
        if collapsed {
            Text("claude").font(.system(size: 11, weight: .semibold))
                .padding(.horizontal, 12).frame(height: 22)
                .glassEffect(.regular, in: .capsule)
        } else {
            HStack(spacing: 6) {
                Image(systemName: "chevron.left").font(.system(size: 13, weight: .medium))
                    .frame(width: 30, height: 30).glassEffect(.regular, in: .circle)
                HStack(spacing: 0) {
                    Color.clear.frame(width: 26)
                    VStack(spacing: 0) {
                        Text("claude").font(.system(size: 12, weight: .semibold))
                        if variant == .d {
                            HStack(spacing: 2) {
                                Text("Terminal")
                                Image(systemName: "chevron.up.chevron.down")
                            }
                            .font(.system(size: 9)).foregroundStyle(.secondary)
                        } else {
                            Text("~/cmux").font(.system(size: 9).monospaced()).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    HStack(spacing: 0) {
                        if variant == .a || variant == .a0 {
                            Image(systemName: "bubble.left").frame(width: 22)
                        }
                        if variant != .a0 {
                            Image(systemName: "iphone").frame(width: 22)
                        }
                    }
                    .font(.system(size: 13, weight: .medium))
                    .frame(minWidth: 26)
                }
                .frame(height: 30).glassEffect(.regular, in: .capsule)
                Image(systemName: "square.on.square").font(.system(size: 12, weight: .medium))
                    .frame(width: 30, height: 30).glassEffect(.regular, in: .circle)
            }
        }
    }

    private var floatingCapsule: some View {
        HStack(spacing: 0) {
            Image(systemName: "bubble.left").frame(width: 28, height: 24)
            Image(systemName: "apple.terminal").frame(width: 28, height: 24)
                .background(Color.white.opacity(0.18), in: .capsule)
        }
        .font(.system(size: 11, weight: .medium))
        .padding(2)
        .glassEffect(.regular, in: .capsule)
    }

    private var menu: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Show Chat", systemImage: "bubble.left")
            Label("Paste", systemImage: "doc.on.clipboard")
            Label("Find…", systemImage: "magnifyingglass")
        }
        .font(.system(size: 10))
        .padding(8)
        .glassEffect(.regular, in: .rect(cornerRadius: 12))
    }

    private var terminalText: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(["> fix the toolbar", "", "● Reading Toolbar.swift", "● Edit TabsKitTab.swift",
                     "  +24 -1", "● Running tests…", "", "✓ 12 passed"], id: \.self) { line in
                Text(line.isEmpty ? " " : line)
            }
        }
        .font(.system(size: 9).monospaced())
        .foregroundStyle(.green.opacity(0.85))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.top, 50)
    }
}
#endif
