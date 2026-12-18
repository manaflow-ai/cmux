#if os(iOS)
import CmuxMobileChief
import CmuxMobileDesign
import CmuxMobileModel
import UIKit

/// One root tab's two images: unselected, and selected (SF Symbols' `.fill` twin, as a tab bar
/// draws it). ``ShellTabBarController`` swaps them as the selection moves.
struct ShellTabImages: Equatable {
    let normal: UIImage?
    let selected: UIImage?
}

/// The Workspaces tab's glyph (``DevSwitch/tabsWorkspacesIcon``). The `cmux.` ones are custom
/// symbols with a `.fill` twin (`Symbols/workspaces-symbols.py`); every one reads as several
/// workspaces or the windows one holds, never as a generic stack of anything.
enum WorkspacesTabIcon: String, CaseIterable {
    /// Two terminal windows, a prompt in the front one: many terminal workspaces.
    case stack
    /// One window in three panes, a prompt in the first: a workspace's splits. The default (Aziz's
    /// pick from the HTML comparison in the PR, 2026-12-17), drawn filled whether selected or not:
    /// the outline twin read too thin beside Chief's and Settings' glyphs.
    case panes
    /// A window with vertical tabs at its side: the Mac's workspace sidebar.
    case sidebar
    case terminal
    case windows
    case rail
    /// The stacked layers the tab had before (2026-12-15).
    case layers

    static var current: WorkspacesTabIcon {
        WorkspacesTabIcon(rawValue: DevSwitch.tabsWorkspacesIcon.current()) ?? .panes
    }

    var symbol: String {
        switch self {
        case .stack: "cmux.workspaces.stack"
        case .panes: "cmux.workspaces.panes.fill"
        case .sidebar: "cmux.workspaces.sidebar"
        case .terminal: "apple.terminal.on.rectangle"
        case .windows: "macwindow.on.rectangle"
        case .rail: "sidebar.squares.left"
        case .layers: "square.stack.3d.up"
        }
    }
}

enum ShellTabIcons {
    /// A symbol's pair: the symbol, and its `.fill` twin when there is one.
    static func symbol(_ name: String) -> ShellTabImages {
        let normal = CmuxSymbol.image(name)
        return ShellTabImages(normal: normal, selected: CmuxSymbol.image(name + ".fill") ?? normal)
    }

    /// The Chief tab's pair for `mark`.
    static func chief(_ mark: ChiefTabMark) -> ShellTabImages {
        if let name = mark.symbol { return symbol(name) }
        switch mark {
        case .text(let text):
            return ShellTabImages(normal: ChiefTabMarkArt.text(text, selected: false),
                                  selected: ChiefTabMarkArt.text(text, selected: true))
        case .emoji(let emoji):
            return ShellTabImages(normal: ChiefTabMarkArt.emoji(emoji, selected: false),
                                  selected: ChiefTabMarkArt.emoji(emoji, selected: true))
        case .home, .letter:
            return symbol("house")
        }
    }

    /// The mark the Chief tab shows now: the DEV preview switch (``DevSwitch/tabsChiefMark``) when it
    /// names one, else the main Chief's avatar.
    @MainActor static func chiefMark(_ session: ChiefSession, preview: String = DevSwitch.tabsChiefMark.current()) -> ChiefTabMark {
        switch preview {
        case "unset": return .home
        case "letter": return ChiefTabMark.resolve(avatar: "L")
        case "letters": return ChiefTabMark.resolve(avatar: "AZ")
        case "emoji": return ChiefTabMark.resolve(avatar: "🦊")
        case "symbolic": return ChiefTabMark.resolve(avatar: "字")
        default:
            return ChiefTabMark.resolve(avatar: session.avatar,
                                        kept: session.engineReportIsCurrent ? nil : session.engineReport?.avatar)
        }
    }
}

/// The Chief marks no SF Symbol draws: text in a circle, and an emoji. Each is drawn at the size the
/// bar draws its symbols (``side``) at the screen's scale, so it is as sharp as they are, and over
/// SF Symbols' own `circle` / `circle.fill`, so its ring has their weight.
enum ChiefTabMarkArt {
    /// The tab bar's symbol configuration: iOS 26's bar draws its items' symbols at about this size
    /// (the Workspaces and Settings glyphs measured on iPhone 17 Pro).
    static let configuration = UIImage.SymbolConfiguration(pointSize: 17, weight: .regular, scale: .large)

    /// The circle as the bar draws `x.circle`: its frame is the image's.
    private static func circle(_ filled: Bool) -> UIImage {
        UIImage(systemName: filled ? "circle.fill" : "circle", withConfiguration: configuration)!
    }

    /// Text in the circle, a template the bar tints as it tints the symbols. Selected: the text cut
    /// out of `circle.fill`, as `a.circle.fill` is.
    static func text(_ text: String, selected: Bool) -> UIImage {
        let ring = circle(selected)
        let size = ring.size
        let image = renderer(size).image { context in
            ring.withTintColor(.black).draw(in: CGRect(origin: .zero, size: size))
            let side = min(size.width, size.height)
            let font = UIFont.systemFont(ofSize: side * (text.count > 1 ? 0.4 : 0.52), weight: .semibold)
            let attributed = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: UIColor.black])
            let bounds = attributed.boundingRect(with: size, options: [.usesLineFragmentOrigin], context: nil)
            let origin = CGPoint(x: (size.width - bounds.width) / 2, y: (size.height - bounds.height) / 2)
            if selected { context.cgContext.setBlendMode(.destinationOut) }
            attributed.draw(at: origin)
        }
        return image.withRenderingMode(.alwaysTemplate).withBaselineOffset(fromBottom: ring.baselineOffsetFromBottom ?? 0)
    }

    /// The emoji in its colors, a little inside the circle. Selected adds the ring, in the bar's
    /// selected color (`label`), drawn for light and dark so it follows the appearance.
    static func emoji(_ emoji: String, selected: Bool) -> UIImage {
        let ring = circle(false)
        let size = ring.size
        let draw: (UITraitCollection) -> UIImage = { traits in
            renderer(size, scale: traits.displayScale).image { _ in
                let side = min(size.width, size.height)
                let font = UIFont.systemFont(ofSize: side * (selected ? 0.6 : 0.78))
                let attributed = NSAttributedString(string: emoji, attributes: [.font: font])
                let bounds = attributed.boundingRect(with: size, options: [.usesLineFragmentOrigin], context: nil)
                attributed.draw(at: CGPoint(x: (size.width - bounds.width) / 2, y: (size.height - bounds.height) / 2))
                if selected {
                    ring.withTintColor(UIColor.label.resolvedColor(with: traits)).draw(in: CGRect(origin: .zero, size: size))
                }
            }
        }
        // One image per appearance in an asset: the bar's image view picks the one for its traits.
        let asset = UIImageAsset()
        for style in [UIUserInterfaceStyle.light, .dark] {
            let traits = UITraitCollection { $0.userInterfaceStyle = style; $0.displayScale = screenScale }
            asset.register(draw(traits).withRenderingMode(.alwaysOriginal), with: traits)
        }
        return asset.image(with: UITraitCollection { $0.userInterfaceStyle = .light; $0.displayScale = screenScale })
    }

    private static var screenScale: CGFloat { UITraitCollection.current.displayScale > 0 ? UITraitCollection.current.displayScale : 3 }

    private static func renderer(_ size: CGSize, scale: CGFloat = screenScale) -> UIGraphicsImageRenderer {
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = false
        return UIGraphicsImageRenderer(size: size, format: format)
    }
}
#endif
