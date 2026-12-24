#if os(iOS)
import CmuxMobileDesign
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// The colors of the Settings root's icon tiles: each a soft top-to-bottom gradient, so a tile reads as a
/// small lit object rather than a flat swatch. One per row family, never chosen by the person.
enum SettingsTint: CaseIterable, Sendable {
    case graphite, gray, blue, sky, indigo, purple, pink, red, orange, yellow, green, mint, teal

    /// The tile's top (lighter) and bottom colors.
    var stops: (top: Color, bottom: Color) {
        switch self {
        case .graphite: (Color(tile: 0x4A4A50), Color(tile: 0x1F1F23))
        case .gray: (Color(tile: 0xA5A5AC), Color(tile: 0x7C7C84))
        case .blue: (Color(tile: 0x4FA3FF), Color(tile: 0x1F6FEB))
        case .sky: (Color(tile: 0x7CD3FF), Color(tile: 0x2FA6E6))
        case .indigo: (Color(tile: 0x8C86FF), Color(tile: 0x5A4FE0))
        case .purple: (Color(tile: 0xC78BFF), Color(tile: 0x9452E6))
        case .pink: (Color(tile: 0xFF8AB8), Color(tile: 0xEC4F8F))
        case .red: (Color(tile: 0xFF7A6E), Color(tile: 0xE9443A))
        case .orange: (Color(tile: 0xFFB55C), Color(tile: 0xF5841F))
        case .yellow: (Color(tile: 0xFFD861), Color(tile: 0xF0AE16))
        case .green: (Color(tile: 0x5EDB7C), Color(tile: 0x29B04D))
        case .mint: (Color(tile: 0x6EE6D0), Color(tile: 0x1FB89E))
        case .teal: (Color(tile: 0x5CCFE6), Color(tile: 0x1D9BB8))
        }
    }
}

private extension Color {
    init(tile hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255)
    }
}

/// The root's icon column: a 30 pt tile at Large, growing with the text up to 44 pt, 14 pt to the title.
enum SettingsTileMetrics {
    static let tile: CGFloat = 30
    /// The glyph's square box, as a share of the tile's side.
    static let glyph: CGFloat = 0.6

    static func side(_ size: DynamicTypeSize) -> CGFloat {
        min(CmuxMobileListColumn.scaled(tile, size), 44)
    }

    static func column(_ size: DynamicTypeSize) -> CmuxMobileListColumn {
        CmuxMobileListColumn(mark: side(size), gap: CmuxMobileListColumn.groupedGap)
    }
}

/// What a tile draws: an SF Symbol, or a brand's logo from this module's `Brands` catalog (template SVGs).
enum SettingsGlyph: Sendable, Hashable {
    case symbol(String)
    case brand(String)

    var image: Image {
        switch self {
        case .symbol(let name): Image(systemName: name)
        case .brand(let name): Image(name, bundle: .module)
        }
    }
}

/// A white glyph on a rounded tile of one ``SettingsTint``: the Settings root's row icon.
struct SettingsTile: View {
    let glyph: SettingsGlyph
    let tint: SettingsTint
    @Environment(\.dynamicTypeSize) private var typeSize

    init(symbol: String, tint: SettingsTint) {
        self.init(glyph: .symbol(symbol), tint: tint)
    }

    init(glyph: SettingsGlyph, tint: SettingsTint) {
        self.glyph = glyph
        self.tint = tint
    }

    var body: some View {
        let side = SettingsTileMetrics.side(typeSize)
        let shape = RoundedRectangle(cornerRadius: side * 0.28, style: .continuous)
        // Fitted into one square box, not set at a font size: a font size draws a wide symbol (Devices)
        // far bigger than a compact one (General), so every glyph gets the same 2D bounds instead.
        glyph.image
            .resizable()
            .fontWeight(.semibold)
            .scaledToFit()
            .frame(width: side * SettingsTileMetrics.glyph, height: side * SettingsTileMetrics.glyph)
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.18), radius: 0.5, y: 0.5)
            .settingsTileBackground(tint, side: side)
            .accessibilityHidden(true)
    }
}

extension View {
    /// The tile: a `side` square of `tint`'s gradient, corners at 28% of the side, a hairline rim.
    func settingsTileBackground(_ tint: SettingsTint, side: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: side * 0.28, style: .continuous)
        return frame(width: side, height: side)
            .background(LinearGradient(colors: [tint.stops.top, tint.stops.bottom], startPoint: .top, endPoint: .bottom),
                        in: shape)
            .overlay(shape.strokeBorder(.white.opacity(0.14), lineWidth: 0.5))
    }
}

/// The account row's mark: the person's initials on a ``SettingsTile``-sized gray tile, so the name
/// starts at every other title's x.
struct SettingsInitialsTile: View {
    let initials: String
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let side = SettingsTileMetrics.side(typeSize)
        Text(verbatim: initials)
            .font(.system(size: side * 0.4, weight: .semibold, design: .rounded))
            .foregroundStyle(.white)
            .minimumScaleFactor(0.5)
            .settingsTileBackground(.gray, side: side)
            .accessibilityHidden(true)
    }
}

/// A `Label` drawn as a root row: the tile in the icon column, the title at the other titles' x. For a row
/// another module draws with a plain `Label` (Connect GitHub), whose own icon this replaces.
struct SettingsTileLabelStyle: LabelStyle {
    let symbol: String
    let tint: SettingsTint
    @Environment(\.dynamicTypeSize) private var typeSize

    func makeBody(configuration: Configuration) -> some View {
        CmuxMobileGutterRow(.fixed(SettingsTileMetrics.column(typeSize))) {
            SettingsTile(symbol: symbol, tint: tint)
        } content: {
            configuration.title.foregroundStyle(theme.colors.label)
        }
        .padding(.vertical, 2)
    }
}

/// A Settings root row: tile, title, and on the trailing side a value or a count badge. At accessibility
/// text sizes the value goes under the title, as ``SettingsLabel`` does, so the title never breaks mid-word.
struct SettingsTileLabel: View {
    let title: String
    let glyph: SettingsGlyph
    let tint: SettingsTint
    let value: String?
    let badge: String?
    @Environment(\.dynamicTypeSize) private var typeSize
    /// In the wide layout's list column the row is its title alone, as the system Settings app's
    /// sidebar rows are: the column is narrow (about 180 pt in portrait on iPhone Duo's inner display),
    /// and the value is on the page beside it. A count badge stays.
    @Environment(\.settingsRowValuesHidden) private var valuesHidden

    init(_ title: LocalizedStringResource, symbol: String, tint: SettingsTint, value: String? = nil, badge: String? = nil) {
        self.init(verbatim: String(localized: title), symbol: symbol, tint: tint, value: value, badge: badge)
    }

    init(verbatim title: String, symbol: String, tint: SettingsTint, value: String? = nil, badge: String? = nil) {
        self.init(verbatim: title, glyph: .symbol(symbol), tint: tint, value: value, badge: badge)
    }

    init(verbatim title: String, glyph: SettingsGlyph, tint: SettingsTint, value: String?, badge: String?) {
        self.title = title
        self.glyph = glyph
        self.tint = tint
        self.value = value
        self.badge = badge
    }

    var body: some View {
        let value = valuesHidden ? nil : value
        return CmuxMobileGutterRow(.fixed(SettingsTileMetrics.column(typeSize))) {
            SettingsTile(glyph: glyph, tint: tint)
        } content: {
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 2) {
                    UnbrokenText(title).foregroundStyle(theme.colors.label)
                    if let trailing = value ?? badge {
                        UnbrokenText(trailing).foregroundStyle(theme.colors.label2)
                    }
                }
            } else {
                HStack(spacing: 8) {
                    // Two lines in the list column, as the system Settings app's sidebar wraps "Home Screen & App Library".
                    Text(verbatim: title).font(theme.type.rowTitle).foregroundStyle(theme.colors.label).lineLimit(valuesHidden ? 2 : 1)
                    Spacer(minLength: 8)
                    if let badge {
                        SettingsCountBadge(text: badge)
                    } else if let value {
                        Text(verbatim: value).font(theme.type.rowTitle).foregroundStyle(theme.colors.label2).lineLimit(1)
                    }
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

extension EnvironmentValues {
    /// Settings root rows draw no trailing value (``SettingsTileLabel``): the wide layout's list column.
    @Entry var settingsRowValuesHidden = false
}

/// A small count in a capsule, as Remote Hosts' count in other terminal apps: the Devices row's Macs.
struct SettingsCountBadge: View {
    let text: String

    var body: some View {
        Text(verbatim: text)
            .font(.subheadline.weight(.semibold).monospacedDigit())
            .foregroundStyle(theme.colors.label2)
            .padding(.horizontal, 9)
            .padding(.vertical, 3)
            .frame(minWidth: 26)
            .background(theme.colors.label.color.opacity(0.08), in: .capsule)
    }
}
#endif
