#if os(iOS)
import CmuxMobileDesign
import SwiftUI
import UIKit

/// How the keys above a streamed page's keyboard are drawn. `groups` ships; the others stay
/// behind the DEBUG switch `browser.keybar` (Settings > Developer > Switches, or the launch
/// argument `-devswitch.browser.keybar NAME`) for comparison.
///
/// - `groups` (ships): the keys in three Liquid Glass capsules by what they do (Escape and
///   Tab; the arrows; editing), floating over the page with no bar behind them, as the
///   tab toolbar's controls float.
/// - `capsule`: every key in one glass capsule.
/// - `caps`: each key its own small glass cap, the terminal key row's shape.
public enum StreamKeyBarStyle: String, CaseIterable, Sendable {
    case groups, capsule, caps

    public static let defaultsKey = "devswitch.browser.keybar"
    public static let shipped = StreamKeyBarStyle.groups

    static func named(_ name: String) -> StreamKeyBarStyle { StreamKeyBarStyle(rawValue: name) ?? shipped }
}

/// The keys above a streamed page's keyboard: the page's own keyboard lacks Escape, Tab,
/// arrows and the edit shortcuts. Glass controls that float, like the tab toolbar's, over the
/// page's own black letterbox; Hide Keyboard is pinned at the right, under where the Keyboard
/// button sat.
///
/// The row is the terminal dock's key row in its edges and backing (Aziz, 2026-12-04: "make
/// sure the scroll edge effect is implemented exactly as you have done with the terminal
/// composer bar"): the bar is backed by the letterbox's black and drawn dark, as the
/// terminal's dock is backed by the terminal's background (`bottomBacking`, with a short fade
/// above it) and drawn dark. The page's picture ends above the bar once the Mac answers the
/// shorter page, so the backing is the black the letterbox shows there anyway; what it adds is
/// that nothing light (the old, taller picture for the Mac's latency, a card on the page) runs
/// under the keys, where the edges' effects, drawn toward the backing, showed as dark bands
/// with a hard line (I30 follow-up, Aziz's iPhone 16 Plus).
final class StreamKeyBar: UIView {
    /// The row: 44 pt controls with their lift room above and below.
    static let height: CGFloat = StreamKeyBarMetrics.key + 2 * KeyRowMetrics.liftRoom
    /// The bar's backing: the page's letterbox (`StreamView`'s background), in both appearances.
    static let backing = UIColor.black

    /// The backing: the lift room above the keys fades in from clear (no hard top edge over a
    /// page that runs under the bar, as the terminal's fade above its dock), solid from the keys'
    /// top down, so the keys and the edges' bands are always over the one color.
    private let backingLayer: CAGradientLayer = {
        let layer = CAGradientLayer()
        let black = UIColor.black
        layer.colors = [black.withAlphaComponent(0).cgColor, black.cgColor, black.cgColor]
        return layer
    }()
    private let host: UIHostingController<StreamKeyBarRow>
    private weak var target: StreamView?
    /// The page's controls the row lines up with (the bottom row's, with the horizontal tabs).
    var controls: StreamedBrowserPage.Controls {
        didSet { host.rootView = StreamKeyBarRow(target: target, controls: controls) }
    }

    init(target: StreamView, controls: StreamedBrowserPage.Controls) {
        self.target = target
        self.controls = controls
        host = UIHostingController(rootView: StreamKeyBarRow(target: target, controls: controls))
        super.init(frame: CGRect(x: 0, y: 0, width: 0, height: Self.height))
        autoresizingMask = .flexibleHeight
        backgroundColor = .clear
        layer.addSublayer(backingLayer)
        host.view.backgroundColor = .clear
        host.safeAreaRegions = []
        // Dark over the black backing in both appearances, as the terminal's key row is over
        // its dark dock (light glass drew gray capsules on black, and the edges' soft effect
        // tinted toward a light backing that isn't there).
        host.overrideUserInterfaceStyle = .dark
        host.view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: trailingAnchor),
            host.view.topAnchor.constraint(equalTo: topAnchor),
            host.view.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        accessibilityIdentifier = "browser.keys"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var intrinsicContentSize: CGSize { CGSize(width: UIView.noIntrinsicMetric, height: Self.height) }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backingLayer.frame = bounds
        if bounds.height > 0 {
            backingLayer.locations = [0, NSNumber(value: Double(min(1, KeyRowMetrics.liftRoom / bounds.height))), 1]
        }
        CATransaction.commit()
    }
}

/// The key bar's sizes, on the app's 4 pt grid.
enum StreamKeyBarMetrics {
    /// A key's and Hide Keyboard's height: the 44 pt touch target.
    static let key: CGFloat = 44
    /// A key's width inside a capsule.
    static let keyWidth: CGFloat = 40
    /// Between capsules, and between the last one and Hide Keyboard.
    static let gap: CGFloat = 8
    /// `caps`: one cap's width (as tall as a key), radius and spacing.
    static let cap: CGFloat = 40
    static let capRadius: CGFloat = 10
    static let capSpacing: CGFloat = 4
    /// Glyph size, as the tab toolbar's.
    static let glyph: CGFloat = 17
}

/// What the bar shows, in order. Paste and Hide Keyboard are not page keys.
enum StreamKeyBarItem: Hashable {
    case key(StreamedBrowserKey)
    case paste

    var symbol: String {
        switch self {
        case let .key(key): key.symbol
        case .paste: "doc.on.clipboard"
        }
    }

    var title: String {
        switch self {
        case let .key(key): key.title
        case .paste: String(localized: "mobile.browser.key.paste", defaultValue: "Paste", bundle: .module)
        }
    }

    var identifier: String {
        switch self {
        case let .key(key): "browser.key.\(key.rawValue)"
        case .paste: "browser.key.paste"
        }
    }

    var repeats: Bool {
        if case let .key(key) = self { [.left, .up, .down, .right].contains(key) } else { false }
    }

    /// The `groups` style's capsules: what you reach for together.
    static let groups: [[StreamKeyBarItem]] = [
        [.key(.escape), .key(.tab)],
        [.key(.left), .key(.up), .key(.down), .key(.right)],
        [.key(.undo), .key(.selectAll), .key(.cut), .key(.copy), .paste],
    ]

    /// Every item, in the bar's order.
    static let all: [StreamKeyBarItem] = groups.flatMap { $0 }
}

struct StreamKeyBarRow: View {
    weak var target: StreamView?
    let controls: StreamedBrowserPage.Controls
    @AppStorage(StreamKeyBarStyle.defaultsKey) private var styleName = ""
    /// Keys whose center is past either edge of the scroller (`KeyBarClipping`): hidden from
    /// accessibility and offered as row actions, as the terminal's key row does.
    @State private var clipped: Set<StreamKeyBarItem> = []

    var body: some View {
        let style = StreamKeyBarStyle.named(styleName)
        // Hide Keyboard sits beside the scroller, not over it (the terminal's pinned keys): the
        // scroller ends at it and clips its keys at its own bounds, so no key is drawn under
        // or past its glass (as a `safeAreaBar` keys slid under it and out to the screen's
        // edge beyond it).
        HStack(spacing: 0) {
            ScrollView(.horizontal) {
                keys(style)
            }
            .scrollIndicators(.hidden)
            // The terminal key row's edges (`KeyRowScrollEdges`), in the backing's black:
            // classic's 24 pt fade at the leading edge, and since Hide Keyboard is pinned at
            // this row's trailing end, the same fade there, so keys dissolve into it as the
            // terminal's dissolve into its pinned keys (iOS's soft edge alone left them cut
            // hard against it).
            .keyRowScrollEdges(background: Color(uiColor: StreamKeyBar.backing), keyHeight: StreamKeyBarMetrics.key,
                               trailingFade: true)
            // Room above and below the keys for the glass's lift on touch.
            .contentMargins(.vertical, KeyRowMetrics.liftRoom, for: .scrollContent)
            // The keys' inset from the screen's side is the scroller's leading inset, and the gap
            // before Hide Keyboard its trailing inset (the terminal's gap after its pinned keys):
            // the scroller runs from the screen's edge to Hide Keyboard, so keys dissolve into
            // the gaps, not against a line short of them, and a fade begins only once a key
            // reaches an edge.
            .contentMargins(.leading, controls.side, for: .scrollContent)
            .contentMargins(.trailing, StreamKeyBarMetrics.gap, for: .scrollContent)
            hide
        }
        .frame(height: StreamKeyBar.height)
        .tint(.primary)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("browser.keys.row")
        .accessibilityActions {
            // visible-only: the bar's fixed keys (at most eleven) that are scrolled out of view
            ForEach(StreamKeyBarItem.all.filter { clipped.contains($0) }, id: \.self) { item in
                Button(item.title) { press(item) }
            }
        }
    }

    private func press(_ item: StreamKeyBarItem) {
        switch item {
        case let .key(key): target?.send(key)
        case .paste: target?.pastePhoneClipboard()
        }
    }

    @ViewBuilder private func keys(_ style: StreamKeyBarStyle) -> some View {
        switch style {
        case .groups:
            GlassEffectContainer(spacing: StreamKeyBarMetrics.gap) {
                HStack(spacing: StreamKeyBarMetrics.gap) {
                    // visible-only: three fixed groups of at most five keys, named by their first key
                    ForEach(StreamKeyBarItem.groups, id: \.first) { group in
                        capsule(group)
                    }
                }
            }
        case .capsule:
            GlassEffectContainer {
                capsule(StreamKeyBarItem.all)
            }
        case .caps:
            GlassEffectContainer(spacing: StreamKeyBarMetrics.capSpacing) {
                HStack(spacing: StreamKeyBarMetrics.capSpacing) {
                    // visible-only: the bar's eleven fixed keys
                    ForEach(StreamKeyBarItem.all, id: \.self) { item in
                        key(item, width: StreamKeyBarMetrics.cap, height: StreamKeyBarMetrics.key)
                            .glassEffect(.regular.interactive(),
                                         in: .rect(cornerRadius: StreamKeyBarMetrics.capRadius, style: .continuous))
                    }
                }
            }
        }
    }

    private func capsule(_ items: [StreamKeyBarItem]) -> some View {
        HStack(spacing: 0) {
            // visible-only: one group's fixed keys (at most eleven)
            ForEach(items, id: \.self) { item in
                key(item, width: StreamKeyBarMetrics.keyWidth, height: StreamKeyBarMetrics.key)
            }
        }
        .padding(.horizontal, StreamKeyBarMetrics.gap / 2)
        .glassEffect(.regular.interactive(), in: .capsule)
    }

    private func key(_ item: StreamKeyBarItem, width: CGFloat, height: CGFloat) -> some View {
        let isClipped = clipped.contains(item)
        return Button {
            press(item)
        } label: {
            Image(systemName: item.symbol)
                .font(.system(size: StreamKeyBarMetrics.glyph, weight: .medium))
                .foregroundStyle(.primary)
                .frame(width: width, height: height)
                .contentShape(.rect)
        }
        // The glass under the key (its capsule's, or its own cap) is the pressed look.
        .buttonStyle(.cmuxPressGlass)
        .buttonRepeatBehavior(item.repeats ? .enabled : .disabled)
        .onGeometryChange(for: Bool.self) { proxy in
            KeyBarClipping().isActivatable(CGRect(origin: .zero, size: proxy.size), in: proxy.bounds(of: .scrollView))
        } action: { visible in
            if visible == clipped.contains(item) {
                if visible { clipped.remove(item) } else { clipped.insert(item) }
            }
        }
        // A key scrolled past an edge is neither read nor tapped.
        .accessibilityHidden(isClipped)
        .allowsHitTesting(!isClipped)
        .accessibilityLabel(Text(item.title))
        .accessibilityIdentifier(item.identifier)
    }

    /// Hide Keyboard: a glass circle centered under where the Keyboard button sat.
    private var hide: some View {
        Button {
            target?.done()
        } label: {
            Image(systemName: "keyboard.chevron.compact.down")
                .font(.system(size: StreamKeyBarMetrics.glyph, weight: .medium))
                .foregroundStyle(.primary)
                .frame(width: StreamKeyBarMetrics.key, height: StreamKeyBarMetrics.key)
                .contentShape(.circle)
        }
        .buttonStyle(.cmuxPressGlass)
        .glassEffect(.regular.interactive(), in: .circle)
        .padding(.trailing, controls.side + (controls.size - StreamKeyBarMetrics.key) / 2)
        .accessibilityLabel(Text(String(localized: "mobile.browser.sim.hideKeyboard", defaultValue: "Hide Keyboard", bundle: .module)))
        .accessibilityIdentifier("browser.key.done")
    }
}
#endif
