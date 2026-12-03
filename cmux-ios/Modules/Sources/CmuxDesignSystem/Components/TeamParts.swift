import SwiftUI

/// Up to five 7 pt dots, 4 pt apart, one per Mac (green online, gray offline), then "+N";
/// "No Macs" when there are none.
public struct MacPresenceDots: View {
    let dots: [Bool]
    let overflow: Int

    /// - Parameters:
    ///   - dots: One per Mac shown, true when it is online.
    ///   - overflow: How many more Macs there are than dots.
    public init(dots: [Bool], overflow: Int = 0) {
        self.dots = dots
        self.overflow = overflow
    }

    /// The dots and overflow for a team's Macs, online or not, in order.
    public init(online: [Bool]) {
        self.init(dots: Array(online.prefix(Sizing.macDotLimit)), overflow: max(0, online.count - Sizing.macDotLimit))
    }

    public var body: some View {
        HStack(spacing: Sizing.macDotSpacing) {
            if dots.isEmpty {
                Text("No Macs").font(Typeface.meta).foregroundStyle(Palette.label2)
            }
            ForEach(Array(dots.enumerated()), id: \.offset) { _, online in
                Circle()
                    .fill(online ? Palette.success : Palette.offline)
                    .frame(width: Sizing.macDot, height: Sizing.macDot)
                    .animation(Motion.snap.animation.unlessReduceMotion, value: online)
            }
            if overflow > 0 {
                Text(verbatim: "+\(overflow)")
                    .font(Typeface.meta)
                    .foregroundStyle(Palette.label2)
                    .padding(.leading, Spacing.xxs)
            }
        }
        .frame(height: 16)
    }
}

/// A team's row in a list of teams: its 36 pt avatar, its name, and its Macs' presence dots.
/// 60 pt tall; the selected row gets a `fillSelected` rounded background and a semibold name.
///
/// A list that does not know the teams' Macs uses the initializer without `dots`: the row is
/// the avatar and the name alone, never a made-up "No Macs".
public struct TeamRow: View {
    let name: String
    let colorHex: String?
    let glyph: String?
    let transparent: Bool
    let dots: [Bool]?
    let overflow: Int
    /// How many of the team's Macs are online, the ones past the dots included. Nil: counted
    /// from the dots.
    let onlineCount: Int?
    let isSelected: Bool

    /// The gap from the avatar column to the name.
    public nonisolated static let avatarGap: CGFloat = 12
    /// The name's x from the screen edge: the side margin, the avatar column, the gap.
    public nonisolated static let textLeading: CGFloat = Spacing.xl + Sizing.teamAvatar + avatarGap

    public init(
        name: String,
        colorHex: String?,
        glyph: String? = nil,
        transparent: Bool = false,
        dots: [Bool],
        overflow: Int = 0,
        onlineCount: Int? = nil,
        isSelected: Bool
    ) {
        self.name = name
        self.colorHex = colorHex
        self.glyph = glyph
        self.transparent = transparent
        self.dots = dots
        self.overflow = overflow
        self.onlineCount = onlineCount
        self.isSelected = isSelected
    }

    /// A team with all of its Macs, one entry each, true when online: up to five dots, the online
    /// Macs first, then "+N", and VoiceOver counts every Mac. Nil: the Macs are not known here,
    /// and the row has no presence line.
    public init(
        name: String,
        colorHex: String?,
        glyph: String? = nil,
        transparent: Bool = false,
        macsOnline: [Bool]?,
        isSelected: Bool
    ) {
        self.name = name
        self.colorHex = colorHex
        self.glyph = glyph
        self.transparent = transparent
        dots = macsOnline.map { macs in
            Array((macs.filter { $0 } + macs.filter { !$0 }).prefix(Sizing.macDotLimit))
        }
        overflow = max(0, (macsOnline?.count ?? 0) - Sizing.macDotLimit)
        onlineCount = macsOnline?.count(where: { $0 })
        self.isSelected = isSelected
    }

    /// A team whose Macs are not known here: no presence line.
    public init(name: String, colorHex: String?, glyph: String? = nil, transparent: Bool = false, isSelected: Bool) {
        self.name = name
        self.colorHex = colorHex
        self.glyph = glyph
        self.transparent = transparent
        dots = nil
        overflow = 0
        onlineCount = nil
        self.isSelected = isSelected
    }

    /// What VoiceOver reads after the name: the Macs' presence, or nothing when it is not known.
    /// `online` is how many Macs are online, the ones past the dots included; nil counts the dots.
    public nonisolated static func presenceWords(dots: [Bool]?, overflow: Int, online: Int? = nil) -> String {
        guard let dots else { return "" }
        if dots.isEmpty { return "No Macs" }
        return "\(online ?? dots.filter { $0 }.count) of \(dots.count + overflow) Macs online"
    }

    public var body: some View {
        HStack(spacing: Self.avatarGap) {
            TeamAvatar(name: name, colorHex: colorHex, glyph: glyph, size: Sizing.teamAvatar, transparent: transparent)
            VStack(alignment: .leading, spacing: 5) {
                Text(name)
                    .font(isSelected ? Typeface.rowTitleStrong : Typeface.rowTitle)
                    .foregroundStyle(Palette.label)
                    .lineLimit(1)
                if let dots { MacPresenceDots(dots: dots, overflow: overflow) }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Spacing.xl - Sizing.selectedRowInset)
        .frame(height: Sizing.teamRow)
        .background {
            RoundedRectangle(cornerRadius: Radius.selectedRow, style: .continuous)
                .fill(Palette.fillSelected)
                .opacity(isSelected ? 1 : 0)
        }
        .contentShape(.rect)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name)
        .accessibilityValue(Self.presenceWords(dots: dots, overflow: overflow, online: onlineCount))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }
}

/// The tag that tells same-name Macs apart ("3F2A"), drawn next to the name wherever a row
/// shows it. 11 pt at the default text size, growing with Dynamic Type up to twice that.
public struct MacNameTag: View {
    @ScaledMetric(relativeTo: .caption2) private var size: CGFloat = 11
    let tag: String

    public init(_ tag: String) {
        self.tag = tag
    }

    public var body: some View {
        Text(verbatim: tag)
            .font(.system(size: min(size, 22), weight: .semibold, design: .monospaced))
            .foregroundStyle(Palette.label2)
            .padding(.horizontal, Spacing.xs)
            .padding(.vertical, Spacing.xxs)
            .background(Palette.fillSelected, in: .rect(cornerRadius: Radius.tag, style: .continuous))
            .fixedSize()
    }
}
