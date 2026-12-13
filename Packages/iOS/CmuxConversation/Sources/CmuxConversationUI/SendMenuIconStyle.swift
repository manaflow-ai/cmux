#if canImport(UIKit)
import CmuxConversationGeometry
import UIKit

/// How the "+" menu's rows draw their icons: today's Messages artwork, or one
/// of the prototypes to try by hand. DEBUG/Demo builds pick one with the dev
/// switch `chief.plusMenuIcons` (`devswitch.chief.plusMenuIcons`, Settings >
/// Developer > Switches); a missing or unknown value, and every build without
/// the Developer page, keeps `.messages`.
///
/// Every style draws inside the same 54 pt slot at `iconLeading`, centered on
/// the 66 pt row, so the label starts at the same x in each (`.none` alone
/// starts it at the slot's leading edge, as there is no icon).
enum SendMenuIconStyle: String, CaseIterable {
    /// Today: Messages' Camera and Photos artwork, Files drawn to match.
    case messages
    /// A: SF Symbols, one weight and scale, in the label's own color, no plate.
    case mono
    /// B: the same symbols in the app's accent blue.
    case tinted
    /// C: filled glyphs on a rounded-square color tile, as Settings draws rows.
    case tiles
    /// D: each symbol on its own small liquid-glass disc.
    case glass
    /// E: no icons, text only.
    case none

    static let defaultsKey = "devswitch.chief.plusMenuIcons"

    static var current: SendMenuIconStyle {
        UserDefaults.standard.string(forKey: defaultsKey).flatMap(SendMenuIconStyle.init(rawValue:)) ?? .messages
    }

    /// Where the label starts in the row.
    var labelX: CGFloat {
        self == .none ? SendMenuGeometry.iconLeading : SendMenuGeometry.iconLeading + SendMenuGeometry.iconSize + SendMenuGeometry.iconToLabel
    }

    /// The symbol drawn for each row in the symbol styles: outline glyphs for
    /// the plate-less styles, filled ones on a tile.
    static func symbol(for kind: SendMenuIcons.Kind, filled: Bool) -> String {
        switch kind {
        case .camera: filled ? "camera.fill" : "camera"
        case .photos: filled ? "photo.fill.on.rectangle.fill" : "photo.on.rectangle"
        case .files: filled ? "folder.fill" : "folder"
        }
    }

    /// The tile color in `.tiles`: system colors, so they follow light and dark.
    static func tileColor(for kind: SendMenuIcons.Kind) -> UIColor {
        switch kind {
        case .camera: .systemGray
        case .photos: .systemOrange
        case .files: .systemBlue
        }
    }

    /// One configuration for every glyph of a style, so weights and optical
    /// sizes match across rows (the old rows mixed 25 pt semibold symbols with
    /// full-color artwork).
    static let glyph = UIImage.SymbolConfiguration(pointSize: 21, weight: .medium, scale: .medium)
    static let tileGlyph = UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold, scale: .medium)
    /// The tile and glass disc sides inside the 54 pt slot.
    static let tileSide: CGFloat = 36
    static let discSide: CGFloat = 40

    /// The row's icon view, sized to the 54 pt slot; nil for `.none`.
    @MainActor
    func iconView(for kind: SendMenuIcons.Kind?, fallbackArtwork: UIImage?) -> UIView? {
        let side = SendMenuGeometry.iconSize
        let slot = CGRect(x: 0, y: 0, width: side, height: side)
        switch self {
        case .none:
            return nil
        case .messages:
            let view = UIImageView(image: fallbackArtwork)
            view.contentMode = .center
            view.frame = slot
            return view
        case .mono, .tinted:
            guard let kind else { return nil }
            let view = UIImageView(image: UIImage(systemName: Self.symbol(for: kind, filled: false), withConfiguration: Self.glyph))
            view.tintColor = self == .mono ? .label : .systemBlue
            view.contentMode = .center
            view.frame = slot
            return view
        case .tiles:
            guard let kind else { return nil }
            let container = UIView(frame: slot)
            let tile = UIView(frame: CGRect(x: (side - Self.tileSide) / 2, y: (side - Self.tileSide) / 2, width: Self.tileSide, height: Self.tileSide))
            tile.backgroundColor = Self.tileColor(for: kind)
            tile.layer.cornerRadius = 9
            tile.layer.cornerCurve = .continuous
            let glyph = UIImageView(image: UIImage(systemName: Self.symbol(for: kind, filled: true), withConfiguration: Self.tileGlyph))
            glyph.tintColor = .white
            glyph.contentMode = .center
            glyph.frame = tile.bounds
            tile.addSubview(glyph)
            container.addSubview(tile)
            return container
        case .glass:
            guard let kind else { return nil }
            let container = UIView(frame: slot)
            let disc = makeGlassView(cornerRadius: Self.discSide / 2)
            disc.frame = CGRect(x: (side - Self.discSide) / 2, y: (side - Self.discSide) / 2, width: Self.discSide, height: Self.discSide)
            if #unavailable(iOS 26.0) { disc.backgroundColor = .tertiarySystemFill }
            let glyph = UIImageView(image: UIImage(systemName: Self.symbol(for: kind, filled: false), withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .medium, scale: .medium)))
            glyph.tintColor = .label
            glyph.contentMode = .center
            glyph.frame = disc.bounds
            disc.contentView.addSubview(glyph)
            container.addSubview(disc)
            return container
        }
    }
}
#endif
