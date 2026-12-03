#if os(iOS)
import SwiftUI

/// The coordinate space of the tabs screen (its top-left corner, `TabsScreenSpace`): the strip's
/// quick-slide gestures report finger locations in it, and the layer draws in it.
let quickSlideSpace = TabsScreenSpace.name

/// What a quick slide is doing right now, shared by the strip (whose gestures start the scrub,
/// the drop and the fling) and the layer over the page (which draws them).
@MainActor @Observable final class QuickSlideState {
    enum Phase: Equatable {
        case idle
        /// The finger is on the edge rail.
        case railing
        /// The strip was held and turned into a scrubber.
        case scrubbing
        /// The strip was pulled down: the drawer follows the finger.
        case dropping
        /// The drawer stays open for taps (a short pull lifted on no tile).
        case dropOpen
        /// The strip is being dragged or thrown in `fling` mode.
        case flinging
    }

    var phase: Phase = .idle
    /// The entry under the finger (an index into the strip's entries).
    private(set) var hover: Int?
    /// The finger, in `quickSlideSpace`.
    var finger: CGPoint = .zero
    /// The strip's row position while flinging, as a fractional page.
    var flingPosition: CGFloat = 0
    /// Bumped on every entry the finger crosses (the selection haptic's trigger).
    private(set) var ticks = 0
    /// Bumped on a jump (the impact haptic's trigger).
    private(set) var jumps = 0
    /// What the last gesture did, for UI tests (the quick slide's accessibility value).
    var trace = "idle"

    func setHover(_ index: Int?) {
        guard index != hover else { return }
        hover = index
        if index != nil { ticks += 1 }
    }

    func begin(_ phase: Phase, hover: Int?) {
        self.phase = phase
        self.hover = hover
        ticks = 0
    }

    func end() {
        phase = .idle
        hover = nil
    }

    func didJump() { jumps += 1 }
}

/// Where each quick slide sits on the screen (`quickSlideSpace` points).
struct QuickSlideGeometry: Equatable {
    var size: CGSize
    /// The paged strip's frame in the top bar.
    var strip: CGRect
    /// The strip's entries (tabs, then New Tab).
    var count: Int
    /// The lowest point the rail reaches (above the composer or the keyboard).
    var railBottom: CGFloat
    /// The lowest point the drawer reaches.
    var dropBottom: CGFloat

    /// The scrubber spans the strip, inset so the first and the last tick clear Back and Tabs.
    var scrubTrack: QuickSlideTrack {
        QuickSlideTrack(count: count, start: strip.minX + 10, length: max(1, strip.width - 20))
    }

    var railFrame: CGRect {
        let top = strip.maxY + 40
        return CGRect(x: size.width - QuickSlideGeometry.railWidth, y: top, width: QuickSlideGeometry.railWidth,
                      height: max(120, railBottom - top))
    }

    var railTrack: QuickSlideTrack {
        QuickSlideTrack(count: count, start: railFrame.minY + 8, length: max(1, railFrame.height - 16))
    }

    var dropGrid: QuickSlideGrid {
        let top = strip.maxY + 12
        return QuickSlideGrid(count: count, columns: count <= 4 ? 2 : 3,
                              frame: CGRect(x: 12, y: top, width: size.width - 24, height: max(120, dropBottom - top)),
                              gap: 8, maxTile: 58)
    }

    static let railWidth: CGFloat = 28
}

/// The strip's link to the quick slide: the mode, its shared state, where it is and what a jump does.
struct QuickSlideContext {
    var mode: TabsKitQuickSlide
    var state: QuickSlideState
    var geometry: QuickSlideGeometry
    /// Make `entries[index]` the active tab (New Tab makes one).
    var onJump: (Int) -> Void
}

/// The quick slide's own views over the page: the rail, the scrubber and its magnified preview,
/// the drawer, the fling's counter; and its VoiceOver element (adjustable: swipe up or down to
/// step a tab, actions for the first tab, the last tab and New Tab).
struct QuickSlideLayer: View {
    var context: QuickSlideContext
    var entries: [StripEntry]
    var activeIndex: Int
    /// A small live preview of `entries[i]` (nil: New Tab).
    var preview: (Int) -> AnyView?

    @Environment(\.tabsKitTheme) private var theme
    @GestureState private var railLive = false

    private var state: QuickSlideState { context.state }
    private var g: QuickSlideGeometry { context.geometry }
    private var lastTab: Int { entries.lastIndex { if case .tab = $0 { true } else { false } } ?? 0 }
    private var newTab: Int? { entries.lastIndex { $0.id == PagedTabStrip.newTabID } }

    var body: some View {
        ZStack(alignment: .topLeading) {
            switch context.mode {
            case .off: EmptyView()
            case .rail: rail
            case .scrub: if state.phase == .scrubbing { scrubber }
            case .drop: if state.phase == .dropping || state.phase == .dropOpen { drawer }
            case .fling: if state.phase == .flinging { flingCounter }
            }
            accessibilityControl
        }
        .frame(width: g.size.width, height: g.size.height, alignment: .topLeading)
        .sensoryFeedback(.selection, trigger: state.ticks)
        .sensoryFeedback(.impact(weight: .medium), trigger: state.jumps)
        .animation(theme.motion.resolve(.spring(response: 0.28, dampingFraction: 0.86)), value: state.phase)
    }

    private func jump(_ index: Int, via: String) {
        guard entries.indices.contains(index) else { return }
        state.trace = "\(via) -> \(index) of \(entries.count) ticks \(state.ticks)"
        state.didJump()
        context.onJump(index)
    }

    // MARK: Rail (Contacts' section index)

    private var rail: some View {
        let f = g.railFrame, track = g.railTrack
        let live = state.phase == .railing
        let shown = Set(track.labeled(spacing: 15))
        // At rest a slim pill of dots, one per tab and the current one lit, on the page's own
        // ground so it reads over a black terminal in light mode and never sits on its text
        // (fleet shots, 2026-12-03); under the finger the full rail with each tab's glyph.
        let width: CGFloat = live ? f.width - 4 : 12
        return ZStack(alignment: .topLeading) {
            // A neutral gray reads on a black terminal and on a white page alike (the page's own
            // ground did not: fleet shots, 2026-12-03); glass only while the finger is on it.
            Group {
                if live {
                    Capsule().fill(theme.colors.pageBackground.opacity(0.9)).glassEffect(.regular, in: .capsule)
                } else {
                    Capsule().fill(Color(white: 0.5, opacity: 0.38))
                }
            }
            .frame(width: width, height: f.height)
            .offset(x: f.width - width - 2)
            ForEach(Array(entries.indices), id: \.self) { i in
                let hovered = live && state.hover == i
                Group {
                    if live && (shown.contains(i) || hovered) {
                        glyph(i, size: hovered ? 13 : 9)
                    } else {
                        Circle().frame(width: i == activeIndex ? 5 : 3, height: i == activeIndex ? 5 : 3)
                    }
                }
                .foregroundStyle(i == activeIndex ? theme.colors.accent : (live ? theme.colors.label : Color.white))
                .opacity(live || i == activeIndex ? 1 : 0.85)
                .position(x: f.width - 2 - width / 2, y: track.center(of: i) - f.minY)
            }
        }
        .frame(width: f.width, height: f.height)
        .contentShape(.rect)
        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named(quickSlideSpace))
            .updating($railLive) { _, live, _ in live = true }
            .onChanged { v in
                if state.phase != .railing { state.begin(.railing, hover: nil) }
                state.finger = v.location
                state.setHover(track.index(at: v.location.y))
            }
            .onEnded { v in
                let index = track.index(at: v.location.y)
                state.end()
                jump(index, via: "rail")
            })
        .onChange(of: railLive) { _, live in
            // A touch the system took (a navigation swipe) ends with no `onEnded`.
            if !live, state.phase == .railing { state.end() }
        }
        .position(x: f.midX, y: f.midY)
        .overlay(alignment: .topLeading) {
            if live, let hover = state.hover {
                let y = min(max(track.center(of: hover), f.minY + 50), f.maxY - 50)
                callout(hover, compact: false)
                    .position(x: f.minX - 12 - Self.calloutWidth / 2, y: y)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .accessibilityHidden(true)
    }

    // MARK: Scrubber (hold the strip)

    private var scrubber: some View {
        let s = g.strip, track = g.scrubTrack
        let shown = Set(track.labeled(spacing: 13))
        return ZStack(alignment: .topLeading) {
            Capsule()
                .fill(theme.colors.pageBackground.opacity(0.92))
                .glassEffect(.regular, in: .capsule)
                .frame(width: s.width, height: s.height)
                .position(x: s.midX, y: s.midY)
            ForEach(Array(entries.indices), id: \.self) { i in
                let x = track.center(of: i)
                // The Dock's magnification: ticks swell as the finger nears them.
                let near = max(0, 1 - abs(x - state.finger.x) / 44)
                Group {
                    if shown.contains(i) || state.hover == i {
                        glyph(i, size: 10 + 9 * near)
                    } else {
                        Circle().frame(width: 3 + 3 * near, height: 3 + 3 * near)
                    }
                }
                .foregroundStyle(state.hover == i ? theme.colors.accent : theme.colors.label.opacity(i == activeIndex ? 1 : 0.6))
                .position(x: x, y: s.midY - 6 * near)
            }
            if let hover = state.hover {
                callout(hover, compact: false)
                    .position(x: min(max(track.center(of: hover), Self.calloutWidth / 2 + 10), g.size.width - Self.calloutWidth / 2 - 10),
                              y: s.maxY + 14 + Self.calloutHeight / 2)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .transition(.opacity)
    }

    // MARK: Drawer (pull the strip down)

    private var drawer: some View {
        let grid = g.dropGrid
        let open = state.phase == .dropOpen
        return ZStack(alignment: .topLeading) {
            // Dims the page; a tap on it closes an open drawer.
            Color.black.opacity(0.18)
                .frame(width: g.size.width, height: g.size.height)
                .contentShape(.rect)
                .onTapGesture { state.end(); state.trace = "drop closed" }
                .allowsHitTesting(open)
                .accessibilityHidden(true)
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .fill(.clear)
                .glassEffect(.regular, in: .rect(cornerRadius: 26))
                .frame(width: grid.frame.width, height: grid.height)
                .position(x: grid.frame.midX, y: grid.frame.minY + grid.height / 2)
            ForEach(Array(entries.indices), id: \.self) { i in
                let r = grid.tile(i)
                tile(i, height: r.height, hovered: state.hover == i)
                    .frame(width: r.width, height: r.height)
                    .position(x: r.midX, y: r.midY)
                    .allowsHitTesting(open)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("tabs.quickSlide.drawer")
        .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
    }

    private func tile(_ i: Int, height: CGFloat, hovered: Bool) -> some View {
        Button {
            state.end()
            jump(i, via: "drop tap")
        } label: {
            HStack(spacing: 6) {
                glyph(i, size: 13)
                Text(title(i))
                    .font(.system(size: height < 40 ? 12 : 13, weight: .medium))
                    .lineLimit(height < 40 ? 1 : 2)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .foregroundStyle(hovered ? Color.white : theme.colors.label)
            .padding(.horizontal, 9)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(hovered ? theme.colors.accent : theme.colors.label.opacity(i == activeIndex ? 0.14 : 0.06))
            }
            .overlay {
                if i == activeIndex {
                    RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(theme.colors.accent, lineWidth: 1.5)
                }
            }
            .scaleEffect(hovered ? 1.05 : 1)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("tabs.quickSlide.tile.\(entries[i].id)")
        .accessibilityLabel(title(i))
    }

    // MARK: Fling counter

    private var flingCounter: some View {
        let index = min(max(Int(state.flingPosition.rounded()), 0), max(0, entries.count - 1))
        return Text("\(index + 1) of \(entries.count) · \(title(index))")
            .font(.system(size: 13, weight: .semibold).monospacedDigit())
            .lineLimit(1)
            .foregroundStyle(theme.colors.label)
            .padding(.horizontal, 12)
            .frame(height: 28)
            .glassEffect(.regular, in: .capsule)
            .frame(maxWidth: g.size.width - 80)
            .position(x: g.size.width / 2, y: g.strip.maxY + 22)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .transition(.opacity)
    }

    // MARK: Callout (the magnified tab under the finger)

    static let calloutWidth: CGFloat = 168
    static let calloutHeight: CGFloat = 150

    private func callout(_ i: Int, compact: Bool) -> some View {
        VStack(spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous).fill(theme.colors.pageBackground)
                if let page = preview(i) {
                    page.clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                } else {
                    Image(systemName: "plus").font(.system(size: 28, weight: .regular)).foregroundStyle(theme.colors.label)
                }
            }
            .frame(width: Self.calloutWidth - 16, height: Self.calloutHeight - 52)
            HStack(spacing: 5) {
                glyph(i, size: 11)
                Text(title(i)).font(.system(size: 13, weight: .semibold)).lineLimit(1)
            }
            .foregroundStyle(theme.colors.label)
            Text("\(i + 1) of \(entries.count)")
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundStyle(theme.colors.secondaryLabel)
        }
        .padding(8)
        .frame(width: Self.calloutWidth, height: Self.calloutHeight)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
        .accessibilityHidden(true)
    }

    // MARK: VoiceOver

    /// One adjustable element: the Contacts index reads as "Table index, adjustable"; this one
    /// reads the tab it is on and steps a tab per swipe, jumping as it goes.
    private var accessibilityControl: some View {
        let f = context.mode == .rail ? g.railFrame : CGRect(x: g.strip.minX, y: g.strip.maxY, width: g.strip.width, height: 6)
        return Color.clear
            .frame(width: f.width, height: f.height)
            .position(x: f.midX, y: f.midY)
            .allowsHitTesting(false)
            .accessibilityElement()
            .accessibilityIdentifier("tabs.quickSlide")
            .accessibilityLabel("Quick tab slider")
            .accessibilityValue("\(title(activeIndex)), \(activeIndex + 1) of \(entries.count)")
            .accessibilityHint("Swipe up or down to jump between tabs.")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: jump(min(activeIndex + 1, entries.count - 1), via: "voiceover")
                case .decrement: jump(max(activeIndex - 1, 0), via: "voiceover")
                @unknown default: break
                }
            }
            .accessibilityAction(named: "First tab") { jump(0, via: "voiceover") }
            .accessibilityAction(named: "Last tab") { jump(lastTab, via: "voiceover") }
            .accessibilityAction(named: "New Tab") { if let newTab { jump(newTab, via: "voiceover") } }
    }

    // MARK: Pieces

    private func title(_ i: Int) -> String {
        guard entries.indices.contains(i) else { return "" }
        switch entries[i] {
        case .tab(let tab): return tab.title.isEmpty ? "Untitled" : tab.title
        case .newTab: return "New Tab"
        }
    }

    @ViewBuilder private func glyph(_ i: Int, size: CGFloat) -> some View {
        if entries.indices.contains(i), case .tab(let tab) = entries[i] {
            Image(systemName: tab.systemImage).font(.system(size: size, weight: .semibold))
        } else {
            Image(systemName: "plus").font(.system(size: size + 1, weight: .bold))
        }
    }
}
#endif
