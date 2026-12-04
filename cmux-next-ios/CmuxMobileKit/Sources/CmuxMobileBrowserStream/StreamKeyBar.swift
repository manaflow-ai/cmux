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
/// arrows and the edit shortcuts. A clear accessory view (no keyboard-colored slab) whose
/// glass controls float, like the tab toolbar's; Hide Keyboard is pinned at the right,
/// under where the Keyboard button sat.
final class StreamKeyBar: UIView {
    /// The row: 44 pt controls with 8 pt above and below.
    static let height: CGFloat = StreamKeyBarMetrics.key + 2 * StreamKeyBarMetrics.gap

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
        host.view.backgroundColor = .clear
        host.safeAreaRegions = []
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
}

/// The key bar's sizes, on the app's 4 pt grid.
enum StreamKeyBarMetrics {
    /// A key's and Hide Keyboard's height: the 44 pt touch target.
    static let key: CGFloat = 44
    /// A key's width inside a capsule.
    static let keyWidth: CGFloat = 40
    /// Between capsules, and above and below the row.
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
        case .paste: String(localized: "Paste")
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

    var body: some View {
        let style = StreamKeyBarStyle.named(styleName)
        ScrollView(.horizontal) {
            keys(style)
                .padding(.leading, controls.side)
                .padding(.trailing, StreamKeyBarMetrics.gap)
        }
        .scrollIndicators(.hidden)
        // The keys soften as they slide under Hide Keyboard (the system's scroll edge, as
        // the terminal's key row does).
        .scrollEdgeEffectStyle(.soft, for: .horizontal)
        .safeAreaBar(edge: .trailing, spacing: 0) { hide }
        // Room for the glass's lift on touch, which the scroller would clip.
        .contentMargins(.vertical, StreamKeyBarMetrics.gap, for: .scrollContent)
        .frame(height: StreamKeyBar.height)
        .tint(.primary)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("browser.keys.row")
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
        Button {
            switch item {
            case let .key(key): target?.send(key)
            case .paste: target?.pastePhoneClipboard()
            }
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
        .accessibilityLabel(Text("Hide Keyboard"))
        .accessibilityIdentifier("browser.key.done")
    }
}
#endif
