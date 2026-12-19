#if os(iOS)
import Observation
import SwiftUI

/// What the bottom bar's tab controls draw from (`BarNavigator`): where each live page's row above
/// the toolbar starts, and a scrub while one runs.
@MainActor @Observable final class BarNavigatorState {
    /// Each live page's bottom bar's top edge (the screen's coordinates), by view identity.
    private(set) var barTops: [String: CGFloat] = [:]
    /// A scrub along the dots or the held bar: the tab it started on and the one under the finger.
    var scrub: Scrub?

    struct Scrub: Equatable {
        var start: Int
        var index: Int
    }

    /// Records a page's bar top, only when it moved (a sideways slide reports the same top).
    func setTop(_ top: CGFloat?, for viewID: String) {
        guard let top else {
            if barTops[viewID] != nil { barTops[viewID] = nil }
            return
        }
        if let old = barTops[viewID], abs(old - top) < 0.5 { return }
        barTops[viewID] = top
    }
}

/// The bottom bar's tab controls (`BarNavigator.Style`), over the page at the active tab's bar's
/// top edge, held still on the screen while the page slides under them.
struct BarNavigatorLayer: View {
    var style: BarNavigator.Style
    var state: BarNavigatorState
    var pages: [TabsKitTab]
    /// The active tab's index in `pages`, and the row's fractional page while it moves.
    var active: Int
    var position: CGFloat
    /// Where the active tab's bottom bar starts (the screen's coordinates); nil: none, the controls
    /// sit over the home indicator's inset.
    var barTop: CGFloat?
    var size: CGSize
    var safeBottom: CGFloat
    var safeLeading: CGFloat
    var safeTrailing: CGFloat
    var step: (Int) -> Void
    var jump: (Int) -> Void

    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.colorScheme) private var colorScheme

    /// The gap between the bar's top edge and the controls' bottom.
    private static let gap: CGFloat = 6
    private static let controlHeight: CGFloat = 22

    var body: some View {
        let top = barTop ?? (size.height - safeBottom - 8)
        let y = max(Self.controlHeight, top - Self.gap - Self.controlHeight / 2)
        ZStack(alignment: .topLeading) {
            Color.clear.frame(width: size.width, height: size.height).allowsHitTesting(false)
            switch style {
            case .off:
                EmptyView()
            case .dots:
                dots.position(x: size.width / 2, y: y)
            case .counter:
                counter.position(x: size.width / 2, y: y)
            case .chevrons:
                chevrons(y: y)
            case .scrub:
                EmptyView()
            }
            if let scrub = state.scrub, pages.indices.contains(scrub.index) {
                pill(pages[scrub.index], index: scrub.index)
                    .position(x: size.width / 2, y: max(40, top - 34))
                    .transition(.opacity.combined(with: .scale(scale: 0.92)))
                    .allowsHitTesting(false)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .animation(.easeOut(duration: 0.18), value: top)
        .animation(.easeOut(duration: 0.12), value: state.scrub == nil)
        .sensoryFeedback(.selection, trigger: state.scrub?.index)
    }

    // MARK: Dots

    private var rightToLeft: Bool { layoutDirection == .rightToLeft }

    private var dots: some View {
        let count = pages.count
        let shown = Int(position.rounded())
        let window = BarNavigator.dotWindow(count: count, active: shown)
        let dotsWidth = CGFloat(window.count) * BarNavigator.dotPitch + 12
        return HStack(spacing: 0) {
            // visible-only: the window holds at most BarNavigator.maxDots (9) dots, whatever the tab count.
            ForEach(Array(window), id: \.self) { index in
                // The active dot widens as the row reaches it (it follows a swipe's position).
                let reach = max(0, 1 - abs(position - CGFloat(index)))
                Capsule()
                    .fill(Color.primary.opacity(0.28 + 0.62 * reach))
                    .frame(width: 6 + 8 * reach, height: 6)
                    .scaleEffect(BarNavigator.dotScale(index: index, window: window, count: count))
                    .frame(width: BarNavigator.dotPitch, height: Self.controlHeight)
            }
        }
        .padding(.horizontal, 6)
        .cmuxTabsGlassEffect(.regular, in: Capsule())
        .contentShape(Capsule())
        .gesture(dotsGesture(width: dotsWidth))
        .accessibilityElement()
        .accessibilityIdentifier("tabs.barNav.dots")
        .accessibilityLabel(Text("Tabs", comment: "VoiceOver: the bottom bar's page dots for the workspace's tabs"))
        .accessibilityValue(Text(BarNavigator.counterText(active: active, count: count)))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: step(1)
            case .decrement: step(-1)
            @unknown default: break
            }
        }
    }

    /// A tap on the dots steps one tab toward its side; a drag along them scrubs, a tick per tab,
    /// and opens the tab under the finger when it lifts.
    private func dotsGesture(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                let dx = value.translation.width
                guard state.scrub != nil || abs(dx) > 6 else { return }
                let index = BarNavigator.scrubIndex(start: active, translation: dx, pitch: BarNavigator.dotPitch, count: pages.count,
                                                    rightToLeft: rightToLeft)
                if state.scrub == nil { state.scrub = .init(start: active, index: index) } else { state.scrub?.index = index }
            }
            .onEnded { value in
                if let scrub = state.scrub {
                    state.scrub = nil
                    if scrub.index != active { jump(scrub.index) }
                    return
                }
                guard let next = BarNavigator.tapStep(x: value.location.x, width: width, active: active, count: pages.count,
                                                      rightToLeft: rightToLeft) else { return }
                step(next - active)
            }
    }

    // MARK: Counter

    private var counter: some View {
        Menu {
            ForEach(Array(pages.enumerated()), id: \.element.id) { index, tab in
                Button {
                    jump(index)
                } label: {
                    if index == active {
                        Label(tab.title, systemImage: "checkmark")
                    } else {
                        Label(tab.title, systemImage: tab.systemImage)
                    }
                }
            }
        } label: {
            Text(BarNavigator.counterText(active: Int(position.rounded()), count: pages.count))
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .frame(height: Self.controlHeight)
                .cmuxTabsGlassEffect(.regular.interactive(), in: Capsule())
                .contentShape(Capsule())
        }
        .menuOrder(.fixed)
        .accessibilityIdentifier("tabs.barNav.counter")
        .accessibilityLabel(Text("Tabs, \(BarNavigator.counterText(active: active, count: pages.count))",
                                 comment: "VoiceOver: the bottom bar's tab counter, which opens a menu of the tabs"))
    }

    // MARK: Chevrons

    @ViewBuilder private func chevrons(y: CGFloat) -> some View {
        let inset: CGFloat = 12 + Self.controlHeight
        if BarNavigator.step(from: active, by: -1, count: pages.count) != nil {
            chevron(back: true).position(x: rightToLeft ? size.width - safeTrailing - inset : safeLeading + inset, y: y)
        }
        if BarNavigator.step(from: active, by: 1, count: pages.count) != nil {
            chevron(back: false).position(x: rightToLeft ? safeLeading + inset : size.width - safeTrailing - inset, y: y)
        }
    }

    private func chevron(back: Bool) -> some View {
        Button {
            step(back ? -1 : 1)
        } label: {
            Image(systemName: back ? "chevron.backward" : "chevron.forward")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: Self.controlHeight + 10, height: Self.controlHeight + 4)
                .cmuxTabsGlassEffect(.regular.interactive(), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(back ? "tabs.barNav.back" : "tabs.barNav.forward")
        .accessibilityLabel(back ? Text("Previous Tab", comment: "VoiceOver: the bottom bar's button for the tab before")
                                 : Text("Next Tab", comment: "VoiceOver: the bottom bar's button for the tab after"))
    }

    // MARK: Scrub pill

    private func pill(_ tab: TabsKitTab, index: Int) -> some View {
        HStack(spacing: 8) {
            Image(systemName: tab.systemImage)
                .font(.footnote.weight(.semibold))
            Text(tab.title)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
            Text(BarNavigator.counterText(active: index, count: pages.count))
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .frame(height: 36)
        .frame(maxWidth: size.width - 64)
        .cmuxTabsGlassEffect(.regular, in: Capsule())
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("tabs.barNav.scrubPill")
    }
}
#endif
