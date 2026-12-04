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
    /// How far the row is scrolled past its start, up to the fade's band
    /// (points): past it the fade no longer changes, so the bar stops updating.
    @State private var scrolled: CGFloat = 0
    @State private var position = ScrollPosition()
    /// The row's keys as the person arranged them (Customize Keys).
    @State private var layout = KeyBarLayoutStore.shared
    @State private var customizing = false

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
                }
                .padding(.leading, TerminalDockMetrics.horizontalInset)
            }
            .contentShape(.rect)
            ScrollView(.horizontal) {
                // Its own view, fed only reference types, so SwiftUI skips the
                // ~30 glass keys' bodies when the bar's body runs again with the
                // same inputs.
                KeyBarScrollerKeys(model: model, clipped: clipped, keys: layout.layout.keys)
            }
            .scrollIndicators(.hidden)
            .scrollPosition($position)
            #if DEBUG
            // UI tests and captures: the row starts scrolled this far
            // (`-cmux-mobile-keybar-offset POINTS`).
            .task {
                guard let offset = KeyBarDebug.initialOffset else { return }
                try? await Task.sleep(for: .seconds(1))
                position.scrollTo(x: offset)
            }
            #endif
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                geometry.contentOffset.x
            } action: { _, new in
                // The raw offset, as classic's: the gap before the first key
                // is a content inset (rest offset -4), so the fade begins only
                // once a key reaches the scroller's edge.
                let clamped = min(KeyRowFade.width, max(0, (new * 2).rounded() / 2))
                if clamped != scrolled { scrolled = clamped }
            }
            // The trailing edge keeps iOS's soft scroll edge effect.
            .scrollEdgeEffectStyle(.soft, for: .trailing)
            // The leading edge is classic cmux iOS's fade (Aziz, 2026-12-03:
            // "see how we implemented it in cmux classic ios app cause it did
            // it perfectly"): keys dissolve over 24 pt as they reach the
            // pinned keys, more the farther the row is scrolled, and not at
            // all at rest (`KeyRowFade`). Classic masked its scroller; here
            // the band is drawn over the keys in the terminal's background,
            // which over the dock's solid backing is the same picture
            // (key x a + background x (1 - a)). A mask over the scroller
            // would also cover the system Paste control, which draws nothing
            // when it judges itself covered; this band covers only the
            // leading 24 pt.
            .scrollEdgeEffectHidden(true, for: .leading)
            .overlay(alignment: .leading) {
                KeyRowLeadingFade(alpha: KeyRowFade().leadingEdgeAlpha(scrolled: scrolled),
                                  background: Color(uiColor: model.hostTheme?.backgroundColor ?? CmuxMobileGhosttyApp.background))
            }
            // Room above and below the 28 pt row for the glass's touch lift,
            // which the scroller would otherwise clip.
            .contentMargins(.vertical, KeyRowGlass.liftRoom, for: .scrollContent)
            // The gap after the pinned keys is the scroller's leading inset
            // (classic): the scroller, and its fade, start right at the
            // pinned keys, so keys dissolve into the gap, not against a line
            // 4 pt short of them.
            .contentMargins(.leading, TerminalDockMetrics.keySpacing, for: .scrollContent)
            .frame(height: TerminalDockMetrics.keyRowHeight + 2 * KeyRowGlass.liftRoom)
            // Pinned at the trailing end, as the leading keys are: the
            // scroller's trailing edge (and its soft edge) meets it.
            KeyBarCustomizeKey { customizing = true }
                .padding(.leading, TerminalDockMetrics.keySpacing)
                .padding(.trailing, TerminalDockMetrics.horizontalInset)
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

#if DEBUG
enum KeyBarDebug {
    /// `-cmux-mobile-keybar-offset POINTS`: the row's starting scroll offset.
    static let initialOffset: CGFloat? = {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-cmux-mobile-keybar-offset"), index + 1 < arguments.count,
              let value = Double(arguments[index + 1]) else { return nil }
        return CGFloat(value)
    }()
}
#endif

/// Classic's leading fade band, drawn over the scroller's first 24 pt in the
/// terminal's background: opaque at the edge by `1 - alpha`, clear at the
/// band's end. Only as tall as the keys, so it never covers terminal text
/// in the row's lift room.
struct KeyRowLeadingFade: View {
    let alpha: Double
    let background: Color

    var body: some View {
        GeometryReader { proxy in
            LinearGradient(colors: [background.opacity(1 - alpha), background.opacity(0)],
                           startPoint: .leading, endPoint: .trailing)
                .frame(width: KeyRowFade().bandWidth(viewportWidth: proxy.size.width),
                       height: TerminalDockMetrics.keyRowHeight)
                .frame(maxHeight: .infinity)
        }
        .opacity(alpha < 1 ? 1 : 0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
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
                        // Paste's system control overhangs its cap into the
                        // gaps; it draws above its neighbours so their glass
                        // never covers it (a covered paste control draws nothing).
                        .zIndex(key == .paste ? 1 : 0)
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
        .keyGlass(armed: false)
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
        Group {
            if key == .paste {
                // The system paste control: no "Allow Paste" prompt (Codex QA F14).
                // The key is a glyph key's glass cap; the control sits on it,
                // centred, at its own size. That size is its minimum: forced
                // to the key's 32 x 28 pt, iOS drew nothing in it and a tap
                // pasted nothing. Its background is clear, so only its glyph
                // shows on the cap. The cap is a sibling under it, never a
                // glass effect around it: inside the glass's own layers the
                // control came out as a black slab on a phone.
                KeyGlassCap()
                    .frame(width: TerminalDockMetrics.minKeyWidth, height: TerminalDockMetrics.keyRowHeight)
                    .overlay { PasteKeyCap(model: model) }
            } else {
                KeyCap(key: key, model: model)
            }
        }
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
struct KeyboardToggleKey: View {
    let model: TerminalModel

    var body: some View {
        let shown = model.keyboardVisible
        Button {
            model.toggleKeyboard()
        } label: {
            Image(systemName: shown ? "keyboard.chevron.compact.down" : "keyboard")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Color.primary.opacity(0.78))
                .contentTransition(.opacity)
                .animation(.easeInOut(duration: 0.2).unlessReduceMotion, value: shown)
        }
        .buttonStyle(KeyCapStyle(width: TerminalDockMetrics.keyRowHeight + 12))
        .keyGlass(armed: false)
        .accessibilityLabel(shown ? "Hide Keyboard" : "Show Keyboard")
        .accessibilityIdentifier("terminal.key.keyboard")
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
        .keyGlass(armed: locked || armed)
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
                // Locked: a 2 pt underline under the armed tint (SPEC M1).
                if locked {
                    Capsule().fill(Color.cmuxMobileOnAccent).frame(height: 2).padding(.horizontal, 7).padding(.bottom, 2)
                }
            }
            .cmuxMobilePressFill(configuration.isPressed,
                                 in: RoundedRectangle(cornerRadius: KeyRowGlass.cornerRadius, style: .continuous))
            .contentShape(.rect(cornerRadius: KeyRowGlass.cornerRadius, style: .continuous))
    }
}

/// The key row's Liquid Glass (classic: `UIButton.Configuration.glass()`,
/// `.prominentGlass()` with the accent when a modifier is armed or locked;
/// the monochrome accent, never blue: design/ios.md).
enum KeyRowGlass {
    static let cornerRadius: CGFloat = 8
    /// Space the scroller leaves above and below its keys for the glass's lift on touch.
    static let liftRoom: CGFloat = 8
}

extension View {
    func keyGlass(armed: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: KeyRowGlass.cornerRadius, style: .continuous)
        return glassEffect(armed ? .regular.tint(Color.cmuxMobileAccent).interactive() : .regular.interactive(), in: shape)
    }
}

/// A key's glass with nothing in it: the cap behind Paste's system control.
struct KeyGlassCap: View {
    var body: some View {
        RoundedRectangle(cornerRadius: KeyRowGlass.cornerRadius, style: .continuous)
            .fill(.clear)
            .keyGlass(armed: false)
            .allowsHitTesting(false)
    }
}

/// The key row's Paste: a `UIPasteControl` that pastes into the terminal
/// surface. A tap on it is the explicit paste gesture iOS trusts, so it never
/// raises the "Allow Paste" prompt (Codex QA F14).
struct PasteKeyCap: UIViewRepresentable {
    let model: TerminalModel

    func makeUIView(context: Context) -> UIPasteControl {
        let configuration = UIPasteControl.Configuration()
        configuration.displayMode = .iconOnly
        configuration.cornerStyle = .medium
        // The glass behind it is the key's (`KeyGlassCap`), like every other key's.
        configuration.baseBackgroundColor = .clear
        // The glyph keys' tint (`KeyCap`: `.primary`).
        configuration.baseForegroundColor = .label
        let control = UIPasteControl(configuration: configuration)
        control.target = model.controller?.surface
        control.accessibilityIdentifier = "terminal.key.paste"
        return control
    }

    /// The control's own size, whatever the key's: smaller than that, iOS
    /// draws nothing in it and ignores its taps. It overhangs the 32 x 28 pt
    /// cap by a few points into the gaps and the row's lift room, unseen.
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIPasteControl, context: Context) -> CGSize? {
        let size = uiView.intrinsicContentSize
        guard size.width > 0, size.height > 0 else { return nil }
        return size
    }

    func updateUIView(_ control: UIPasteControl, context: Context) {
        if control.target == nil { control.target = model.controller?.surface }
    }
}
#endif
