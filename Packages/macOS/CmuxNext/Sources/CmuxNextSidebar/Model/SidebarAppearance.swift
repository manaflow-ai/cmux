public import CmuxNextDesign
public import CmuxNextIcons
public import CoreGraphics
import Foundation

/// Workspace icon: an SF Symbol (tinted with the workspace color, if any),
/// one emoji (on a chip of the workspace color, if any), a color swatch
/// when the workspace has a color and no icon, or the page icon of a
/// browser workspace's front tab when it has neither.
public nonisolated enum WorkspaceIcon: Hashable, Sendable {
    case symbol(String, tint: GroupColor? = nil)
    case swatch(GroupColor)
    /// One emoji, drawn as text, on a chip of `chip` when set.
    case emoji(String, chip: GroupColor? = nil)
    /// The front tab's favicon, drawn as `SidebarFaviconStyle` says (a low-contrast mono icon in the label colour).
    case favicon(SidebarFavicon)
    /// A site whose page has no favicon (none, or not loaded yet): a neutral globe (``pagePlaceholderSymbol``) in the
    /// secondary label colour, in the favicon's slot, so the title stays on the icon column; the favicon replaces it
    /// when it loads (Lawrence default: "a site with no favicon gets a placeholder").
    case pagePlaceholder
    /// A cmux page's own icon (a Cloud desktop's cloud, History's clock) in the favicon's slot, drawn as
    /// ``pagePlaceholder`` is: a cmux page is no site, so it never wears the site globe.
    case page(IconName)

    /// The SF Symbol ``pagePlaceholder`` draws, on every surface that shows a page's favicon (workspace rows, band
    /// items, the hover card's tab rows).
    public static let pagePlaceholderSymbol = "globe"
    /// The globe a page row draws until its favicon loads: the browser tab's own (`tab.browser`), so a row and its tab
    /// show one icon (Lucas 2026-11-14).
    public static let pagePlaceholderIcon = IconName.tabBrowser

    /// This icon without the workspace's color (`sidebar.showColors` off): a swatch is no icon, a
    /// symbol is untinted and an emoji has no chip; a favicon is the page's own.
    public var uncolored: WorkspaceIcon? {
        switch self {
        case .swatch: nil
        case let .symbol(name, _): .symbol(name, tint: nil)
        case let .emoji(text, _): .emoji(text, chip: nil)
        case .favicon, .pagePlaceholder, .page: self
        }
    }

    /// The workspace color a swatch or a symbol's tint draws, for a row restored from the snapshot
    /// (no `SidebarWorkspace.color` yet). Nil for an emoji: Reset Workspace Color keeps its chip
    /// (`SidebarEdits`), so the chip cannot say the workspace still has a color.
    public var color: GroupColor? {
        switch self {
        case let .swatch(color): color
        case let .symbol(_, tint): tint
        case .emoji, .favicon, .pagePlaceholder, .page: nil
        }
    }

    /// The workspace record's `icon` string (workspace-metadata-v1) through
    /// the one icon rule (``IconValue``); nil when it is not an emoji or a
    /// symbol name. Image and SVG assets draw as a placeholder symbol while
    /// their image loads (the mapping's `iconAsset` draws them after).
    public static func parse(_ value: String, color: GroupColor? = nil) -> WorkspaceIcon? {
        switch IconValue(wire: value) {
        case .emoji(let text)?: .emoji(text, chip: color)
        case .symbol(let name)?: .symbol(name, tint: color)
        case .image?, .svg?: .symbol("photo", tint: color)
        case nil: nil
        }
    }
}

/// A favicon image. Compared by image identity, so a row given the same
/// cached icon again does not redraw it.
// crash-allow: CGImage is immutable once created, so sharing it across actors is sound.
public nonisolated struct SidebarFavicon: Hashable, @unchecked Sendable {
    public let image: CGImage
    /// An app's own icon (a full-window helper's): always drawn in its own colours. A filled tile of one ink measures as
    /// a monochrome mark (`SidebarFaviconInk`), and tinted it would be a blank square.
    public let isAppIcon: Bool

    public init(_ image: CGImage) { self.init(image, isAppIcon: false) }

    public init(_ image: CGImage, isAppIcon: Bool) {
        self.image = image
        self.isAppIcon = isAppIcon
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.image === rhs.image }
    public func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(image)) }
}

/// How the sidebar occupies the window: fully shown at the user's width,
/// or fully hidden (zero width, content reaches the window edge). There is
/// no intermediate state.
public nonisolated enum SidebarPresentation: Hashable, Sendable {
    case shown
    case hidden
}
