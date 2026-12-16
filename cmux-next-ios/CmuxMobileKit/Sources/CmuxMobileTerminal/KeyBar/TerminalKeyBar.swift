#if os(iOS)
import AudioToolbox
import CmuxMobileDesign
import SwiftUI

/// The key row (classic cmux iOS's accessory toolbar): pinned at the leading
/// edge the keyboard key, the joystick and the compose key; then a scroller
/// of keys that hug their labels, in classic's order, ending in Hide Toolbar.
/// It shows whether or not the keyboard is up. Each key is its own Liquid
/// Glass cap (classic: `.glass()` / `.prominentGlass()`), in cmux NEXT's
/// small-radius shape; there is no bar behind them.
struct TerminalKeyBar: View {
    let model: TerminalModel
    /// Scroller keys clipped at its edges (`KeyBarClipping`): hidden from
    /// accessibility, offered as row actions.
    @State private var clipped = KeyBarClippedKeys()
    /// The row's keys as the person arranged them (Customize Keys).
    @State private var layout = KeyBarLayoutStore.shared
    @State private var customizing = false
    @AppStorage(CmuxMobilePreferences.Key.tapModeEntry) private var tapModeEntry = TapModeEntry.handKey.rawValue

    var body: some View {
        // The pinned keys sit beside the scroller, not over it: the scroller
        // starts after them and clips its keys at its own bounds, so no key
        // is ever drawn under or through the pinned keys' glass (as a
        // `safeAreaBar` they let keys scroll under their glass and show
        // through it).
        HStack(spacing: 0) {
            GlassEffectContainer(spacing: 0) {
                HStack(spacing: 6) {
                    KeyboardToggleKey(model: model)
                    Joystick(engine: model.joystickEngine)
                    KeyCap(key: .composer, model: model)
                        .accessibilityLabel(model.composerPresented ? "Hide Text Field" : "Show Text Field")
                    if TapModeEntry(rawValue: tapModeEntry) ?? .handKey == .handKey {
                        TapModeKey(model: model)
                    }
                }
                .padding(.leading, TerminalDockMetrics.horizontalInset)
                // The pinned keys keep their own width (the keyboard key widens to spell out
                // "Tap Mode"); the scroller beside them gives way.
                .fixedSize(horizontal: true, vertical: false)
            }
            .contentShape(.rect)
            ScrollView(.horizontal) {
                // Its own view, fed only reference types, so SwiftUI skips the
                // ~30 glass keys' bodies when the bar's body runs again with the
                // same inputs.
                KeyBarScrollerKeys(model: model, clipped: clipped, keys: layout.layout.keys)
            }
            .scrollIndicators(.hidden)
            // Its edges (shared with the browser's key bar, `KeyRowScrollEdges`): the
            // leading edge is classic cmux iOS's fade (Aziz, 2026-12-03: "see how we
            // implemented it in cmux classic ios app cause it did it perfectly"): keys
            // dissolve over 24 pt as they reach the pinned keys, more the farther the row is
            // scrolled, and not at all at rest, drawn in the terminal's background over the
            // dock's solid backing (`bottomBacking`). Customize Keys is pinned at the trailing
            // end, so the trailing edge is the same fade mirrored (Aziz, 2026-12-04: "the scroll
            // edge effect on the right side of the shortcuts scroll should have the exact same
            // scroll edge effect"): keys dissolve into it as they dissolve into the leading
            // pinned keys, full while keys lie past the edge, none at the row's end.
            // `-cmux-mobile-keybar-offset POINTS|end` (DEBUG) starts it scrolled.
            .keyRowScrollEdges(background: Color(uiColor: model.hostTheme?.backgroundColor ?? CmuxMobileGhosttyApp.background),
                               keyHeight: TerminalDockMetrics.keyRowHeight, trailingFade: true)
            // Room above and below the 28 pt row for the glass's touch lift,
            // which the scroller would otherwise clip.
            .contentMargins(.vertical, KeyRowGlass.liftRoom, for: .scrollContent)
            // The gap after the pinned keys is the scroller's leading inset
            // (classic): the scroller, and its fade, start right at the
            // pinned keys, so keys dissolve into the gap, not against a line
            // 4 pt short of them.
            .contentMargins(.leading, TerminalDockMetrics.keySpacing, for: .scrollContent)
            // The gap before Customize Keys is the scroller's trailing inset, the mirror of the
            // leading one: the scroller, and its trailing fade, run right up to the pinned key.
            .contentMargins(.trailing, TerminalDockMetrics.keySpacing, for: .scrollContent)
            .frame(height: TerminalDockMetrics.keyRowHeight + 2 * KeyRowGlass.liftRoom)
            // Pinned at the trailing end, as the leading keys are: the scroller's trailing
            // edge (and its fade) meets it. Drawn below the scroller in its own glass
            // container, as the leading keys are (they come first): a Liquid Glass key lenses
            // what is drawn under it, and drawn above, Customize Keys' leading rim took on the
            // keys fading beside it (up to 4 luma darker with the band on, iPhone 16 Plus
            // simulator, 2026-12-05) while the compose key's never changed.
            GlassEffectContainer(spacing: 0) {
                KeyBarCustomizeKey { customizing = true }
                    .padding(.trailing, TerminalDockMetrics.horizontalInset)
            }
            .zIndex(-1)
        }
        .sheet(isPresented: $customizing) {
            // The row is always dark (it sits on the terminal); the sheet
            // follows the phone's own appearance.
            KeyBarCustomizeSheet(store: layout)
                .preferredColorScheme(Self.systemColorScheme)
        }
        // The row's layout height stays 28 pt.
        .padding(.vertical, -KeyRowGlass.liftRoom)
        .tint(.primary)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("More keys")
        .accessibilityActions {
            ForEach(layout.layout.keys.filter { clipped.keys.contains($0) }, id: \.self) { key in
                Button(key.accessibilityLabel) { model.keyBar(key) }
            }
        }
    }
}

/// Scroller keys whose center is past either edge of the scroller.
/// Observable so only readers of `keys` update when a key crosses an edge.
@Observable @MainActor
final class KeyBarClippedKeys {
    private(set) var keys: Set<KeyBarKey> = []

    func set(_ key: KeyBarKey, clipped: Bool) {
        // Write only on a real change: every write invalidates readers.
        if clipped, !keys.contains(key) { keys.insert(key) }
        if !clipped, keys.contains(key) { keys.remove(key) }
    }
}

/// The scroller's keys, in classic's order, ending in Hide Toolbar.
struct KeyBarScrollerKeys: View {
    let model: TerminalModel
    let clipped: KeyBarClippedKeys
    let keys: [KeyBarKey]

    var body: some View {
        GlassEffectContainer(spacing: 0) {
            HStack(spacing: TerminalDockMetrics.keySpacing) {
                ForEach(keys, id: \.self) { key in
                    KeyBarScrollerKey(key: key, model: model, clipped: clipped)
                }
            }
        }
    }
}

extension TerminalKeyBar {
    /// The phone's appearance, not the dark one the terminal's chrome is forced to.
    static var systemColorScheme: ColorScheme {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        return scene?.traitCollection.userInterfaceStyle == .light ? .light : .dark
    }
}

/// The key row's trailing pinned key: opens Customize Keys.
struct KeyBarCustomizeKey: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "slider.horizontal.3")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Color.primary.opacity(0.78))
        }
        .buttonStyle(KeyCapStyle(width: TerminalDockMetrics.minKeyWidth))
        .keyGlass()
        .accessibilityLabel(Text("Customize Keys"))
        .accessibilityIdentifier("terminal.key.customize")
    }
}

/// One scroller key; it reads only its own clipped flag.
struct KeyBarScrollerKey: View {
    let key: KeyBarKey
    let model: TerminalModel
    let clipped: KeyBarClippedKeys

    var body: some View {
        let isClipped = clipped.keys.contains(key)
        // Paste is a glyph key like Tab or Esc: the same glass cap, size and press. A system
        // `UIPasteControl` (no "Allow Paste" prompt, Codex QA F14) cannot be one: iOS draws it
        // itself, with an opaque background (a clear one came out as a black slab on a phone,
        // Aziz 2026-12-03 and 2026-12-04) at no less than 41 x 34 pt, and draws nothing, nor
        // pastes, when anything covers it or it is made smaller.
        KeyCap(key: key, model: model)
        .onGeometryChange(for: Bool.self) { proxy in
            // The scroll view starts after the pinned keys, so its visible
            // bounds are exactly where a key can be seen.
            KeyBarClipping().isActivatable(CGRect(origin: .zero, size: proxy.size), in: proxy.bounds(of: .scrollView))
        } action: { visible in
            clipped.set(key, clipped: !visible)
        }
        // A key scrolled past an edge is neither read nor tapped.
        .accessibilityHidden(isClipped)
        .allowsHitTesting(!isClipped)
    }
}

/// The key row's first key (classic): the keyboard's glyph while it is down
/// (tap: show it for the last input target), the hide glyph while it is up.
/// The glyph cross-dissolves in 0.2 s.
///
/// Tap Mode's indicator and way out: in Tap Mode the key shows a hand in the
/// accent color (spelled out as "Tap Mode" for a moment when it turns on), and
/// a tap ends the mode and raises the keyboard. A long press turns the mode on
/// or off without raising anything.
struct KeyboardToggleKey: View {
    let model: TerminalModel
    /// "Tap Mode" spelled out beside the hand, for a moment after the mode turns on.
    @State private var spelled = false
    @State private var longPresses = 0
    /// When the long press ran: the same touch's lift is not also a tap (a lift
    /// outside the key runs no tap, so the mark lapses instead of eating the next one).
    @State private var longPressedAt: Date?
    @AppStorage(CmuxMobilePreferences.Key.tapModeEntry) private var entryRaw = TapModeEntry.handKey.rawValue

    var body: some View {
        let shown = model.keyboardVisible
        let entry = TapModeEntry(rawValue: entryRaw) ?? .handKey
        // With its own hand key the mode shows there; this key stays the keyboard's.
        let tapMode = model.tapMode && entry != .handKey
        Button {
            if let at = longPressedAt {
                longPressedAt = nil
                if Date().timeIntervalSince(at) < 3 { return }
            }
            model.toggleKeyboard()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: tapMode ? "hand.tap.fill" : shown ? "keyboard.chevron.compact.down" : "keyboard")
                    .font(.system(size: 13, weight: .medium))
                    .contentTransition(.symbolEffect(.replace))
                if tapMode, spelled {
                    Text("Tap Mode")
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize()
                        .transition(.opacity)
                }
            }
            // The key is as wide as what it shows, never narrower than its resting 40 pt: the
            // glass and the label always lay out together (a fixed width the label outgrew left
            // "Tap Mode" running over the joystick).
            .frame(minWidth: TerminalDockMetrics.keyRowHeight)
            // Latched like a locked modifier: the accent fill, its own ink on it.
            .foregroundStyle(tapMode ? Color.cmuxMobileOnAccent : Color.primary.opacity(0.78))
            .animation(.easeInOut(duration: 0.2).unlessReduceMotion, value: shown)
        }
        .buttonStyle(KeyCapStyle(armed: tapMode))
        .animation(.easeOut(duration: 0.22).unlessReduceMotion, value: tapMode)
        .keyGlass()
        // A long press turns Tap Mode on or off; the tap's action does not run after it.
        .simultaneousGesture(LongPressGesture(minimumDuration: 0.45).onEnded { _ in
            guard entry == .longPress else { return }
            longPressedAt = Date()
            longPresses += 1
            model.toggleTapMode()
        })
        .sensoryFeedback(.impact(weight: .medium), trigger: longPresses)
        .task(id: model.tapModeAnnouncements) {
            guard model.tapMode, model.tapModeAnnouncements > 0 else { return }
            withAnimation(.snappy(duration: 0.28).unlessReduceMotion) { spelled = true }
            // wakeup-allow: how long the label shows (1.6 s); cancelled when the mode changes again.
            try? await Task.sleep(for: .seconds(1.6))
            guard !Task.isCancelled else { return }
            withAnimation(.snappy(duration: 0.28).unlessReduceMotion) { spelled = false }
        }
        .onChange(of: tapMode) { _, on in
            if !on { withAnimation(.easeOut(duration: 0.22).unlessReduceMotion) { spelled = false } }
        }
        .accessibilityLabel(tapMode ? "Tap Mode" : shown ? "Hide Keyboard" : "Show Keyboard")
        .accessibilityValue(tapMode ? "On" : "")
        .accessibilityHint(tapMode ? "Ends Tap Mode and shows the keyboard" : "")
        .accessibilityAction(named: model.tapModeMenuTitle) { model.toggleTapMode() }
        .accessibilityIdentifier("terminal.key.keyboard")
    }
}

/// Tap Mode Entry `handKey`: Tap Mode's own key, pinned after the compose key. A tap turns
/// the mode on or off; while on it is filled with the accent, like a locked modifier, and spells
/// out "Tap Mode" for a moment.
struct TapModeKey: View {
    let model: TerminalModel
    @State private var spelled = false

    var body: some View {
        let on = model.tapMode
        Button {
            model.toggleTapMode()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: on ? "hand.tap.fill" : "hand.tap")
                    .font(.system(size: 13, weight: .medium))
                    .contentTransition(.symbolEffect(.replace))
                if on, spelled {
                    Text("Tap Mode")
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize()
                        .transition(.opacity)
                }
            }
            .frame(minWidth: TerminalDockMetrics.keyRowHeight)
            .foregroundStyle(on ? Color.cmuxMobileOnAccent : Color.primary.opacity(0.78))
        }
        .buttonStyle(KeyCapStyle(armed: on))
        // The fill eases in and out (it snapped off, the hardest change in the row while the composer
        // also came back). The haptic is the model's one tick (`setTapMode`).
        .animation(.easeOut(duration: 0.22).unlessReduceMotion, value: on)
        .keyGlass()
        .task(id: model.tapModeAnnouncements) {
            guard model.tapMode, model.tapModeAnnouncements > 0 else { return }
            withAnimation(.snappy(duration: 0.28).unlessReduceMotion) { spelled = true }
            // wakeup-allow: how long the label shows (1.6 s); cancelled when the mode changes again.
            try? await Task.sleep(for: .seconds(1.6))
            guard !Task.isCancelled else { return }
            withAnimation(.snappy(duration: 0.28).unlessReduceMotion) { spelled = false }
        }
        .onChange(of: on) { _, now in
            if !now { withAnimation(.easeOut(duration: 0.22).unlessReduceMotion) { spelled = false } }
        }
        .accessibilityLabel("Tap Mode")
        .accessibilityValue(on ? "On" : "Off")
        .accessibilityHint("Keeps the keyboard down while you tap and scroll")
        .accessibilityIdentifier("terminal.key.tapMode")
    }
}

/// One key cap: Liquid Glass, 28 pt tall, hugging its label (a glyph key is
/// 32 pt wide), radius 8. A Button keeps the scroller scrollable; arrows
/// repeat while held.
struct KeyCap: View {
    let key: KeyBarKey
    let model: TerminalModel
    @State private var taps = 0
    @AppStorage(CmuxMobilePreferences.Key.keyClicks) private var keyClicks = CmuxMobilePreferences.defaultKeyClicks

    private var stickyState: TerminalStickyModifiers.State? {
        key.modifier.map { model.sticky.state($0) }
    }

    var body: some View {
        let state = stickyState
        let locked = state == .locked
        let armed = if case .armed = state { true } else { false }
        Button {
            taps += 1
            if keyClicks { KeyClick.play() }
            model.keyBar(key)
        } label: {
            Group {
                if let symbol = key.symbolName {
                    Image(systemName: symbol)
                        .font(.system(size: 13, weight: .medium))
                } else {
                    Text(key.label)
                        .font(.system(size: 14, weight: .medium))
                        .lineLimit(1)
                }
            }
            .foregroundStyle(locked || armed ? Color.cmuxMobileOnAccent : key == .hideChrome ? Color.primary.opacity(0.72) : .primary)
        }
        .buttonStyle(KeyCapStyle(locked: locked, armed: armed,
                                 width: key.isGlyph ? TerminalDockMetrics.minKeyWidth : nil))
        .keyGlass()
        .buttonRepeatBehavior(key.repeats ? .enabled : .disabled)
        .sensoryFeedback(.impact(weight: .light, intensity: 0.6), trigger: taps)
        .accessibilityLabel(key.accessibilityLabel)
        .accessibilityValue(locked ? "locked" : armed ? "armed" : "")
        .accessibilityIdentifier("terminal.key.\(key.identifier)")
    }
}

/// The system keyboard's click (Settings → Terminal → Key clicks). The key
/// row is not the keyboard's input view, so `UIDevice.playInputClick` stays
/// silent for it; this plays the same system sound, which follows the
/// ring/silent switch.
enum KeyClick {
    /// `Tock`, the keyboard key click.
    private static let sound: SystemSoundID = 1104

    static func play() { AudioServicesPlaySystemSound(sound) }
}

/// A key cap's shape and size: 28 pt tall, hugging its label (a glyph key is
/// 32 pt wide), radius 8 (cmux NEXT draws no capsules). The glass is
/// `keyGlass`; pressed, the label dims a little under the glass's own lift.
///
/// An armed or locked modifier is the accent filling the key, over its glass (classic's `.prominentGlass()`
/// look), not an accent-tinted glass: the keys share one `GlassEffectContainer`, which draws their glass
/// together, and a tinted key's glass lit the facing rim of each key beside it (Aziz, 2026-12-06: "when a
/// glass shortcut item is highlighted the nearby glass buttons have a reflection of it"; up to 106 of 255
/// luma on his iPhone 17 Pro Max). A fill is the key's own content, drawn above the shared glass, so no other
/// key's glass takes it up (`TerminalKeyGlassSpillUITests`).
struct KeyCapStyle: ButtonStyle {
    var locked = false
    var armed = false
    /// A fixed width; nil hugs the label with a 6 pt inset.
    var width: CGFloat?

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, width == nil ? 6 : 0)
            .frame(minWidth: width ?? TerminalDockMetrics.minKeyWidth, maxWidth: width,
                   minHeight: TerminalDockMetrics.keyRowHeight, maxHeight: TerminalDockMetrics.keyRowHeight)
            .overlay(alignment: .bottom) {
                // Locked: a 2 pt underline on the accent fill (SPEC M1).
                if locked {
                    Capsule().fill(Color.cmuxMobileOnAccent).frame(height: 2).padding(.horizontal, 7).padding(.bottom, 2)
                }
            }
            .cmuxMobilePressFill(configuration.isPressed, rest: locked || armed ? AnyShapeStyle(Color.cmuxMobileAccent) : nil,
                                 in: RoundedRectangle(cornerRadius: KeyRowGlass.cornerRadius, style: .continuous))
            .contentShape(.rect(cornerRadius: KeyRowGlass.cornerRadius, style: .continuous))
    }
}

/// The key row's Liquid Glass (classic: `UIButton.Configuration.glass()`; an armed or locked modifier adds
/// the accent as a fill over it, `KeyCapStyle`: the monochrome accent, never blue: design/ios.md).
enum KeyRowGlass {
    static let cornerRadius: CGFloat = 8
    /// Space the scroller leaves above and below its keys for the glass's lift on touch.
    static let liftRoom = KeyRowMetrics.liftRoom
}

extension View {
    /// Every key's glass is the same, armed or not: a tint on one key's glass shows on its neighbors'.
    func keyGlass() -> some View {
        glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: KeyRowGlass.cornerRadius, style: .continuous))
    }
}
#endif
