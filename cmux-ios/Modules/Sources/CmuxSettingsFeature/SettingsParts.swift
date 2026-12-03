import CmuxDesignSystem
import SwiftUI
import UIKit

// The small pieces every Settings page is built from: the page chrome, the icon column, a row's
// label, the text helpers. Each is one view with one job; none knows a port.

extension View {
    /// A Settings page: the system's inset grouped list on `bgGrouped`, 52 pt rows, an inline
    /// title, neutral controls with green switches.
    func settingsPage(_ title: String) -> some View {
        listStyle(.insetGrouped)
            .environment(\.defaultMinListRowHeight, Sizing.settingsRow)
            .scrollContentBackground(.hidden)
            .background(Palette.bgGrouped.color.ignoresSafeArea())
            .navigationTitle(Text(verbatim: title))
            .navigationBarTitleDisplayMode(.inline)
            .settingsControlTint()
    }

    /// The app's neutral control tint (`label`) for a page whose toggles are switches: pickers,
    /// links and checkmarks follow `label`, switches stay green.
    func settingsControlTint() -> some View {
        tint(Palette.label.color)
            .toggleStyle(SettingsSwitchStyle())
    }

    /// Indents an icon-less row's text to the grouped list's text column, so it starts where the
    /// rows' titles do.
    func settingsTextColumn() -> some View {
        modifier(SettingsTextColumn())
    }
}

/// A switch in the system's green, whatever tint surrounds it. A `Toggle` takes its on-track
/// color from the tint, and the page's tint is `label` (a white track under a white knob in dark).
struct SettingsSwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Toggle(configuration)
            .toggleStyle(.switch)
            .tint(Palette.success.color)
    }
}

private struct SettingsTextColumn: ViewModifier {
    @Environment(\.dynamicTypeSize) private var typeSize

    func body(content: Content) -> some View {
        content.padding(.leading, ListColumn.grouped(typeSize).text)
    }
}

/// A row with its mark in the icon column and its content at the text column. A mark wider than
/// the column (a 28 pt avatar in the 22 pt column) stays centered on it, so the text keeps its x.
/// The separator starts at the text.
struct SettingsGutterRow<Mark: View, Content: View>: View {
    let alignment: VerticalAlignment
    let mark: Mark
    let content: Content
    @Environment(\.dynamicTypeSize) private var typeSize

    init(alignment: VerticalAlignment = .center, @ViewBuilder mark: () -> Mark, @ViewBuilder content: () -> Content) {
        self.alignment = alignment
        self.mark = mark()
        self.content = content()
    }

    var body: some View {
        let column = ListColumn.grouped(typeSize)
        HStack(alignment: alignment, spacing: column.gap) {
            mark.frame(width: column.mark)
            content
                .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
        }
    }
}

/// A settings row icon: a 17 pt line symbol in the 22 pt icon column, both growing with Dynamic
/// Type up to twice their size.
struct SettingsIcon: View {
    let symbol: String
    @ScaledMetric(relativeTo: .body) private var size: CGFloat = 17
    @Environment(\.dynamicTypeSize) private var typeSize

    init(_ symbol: String) {
        self.symbol = symbol
    }

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: min(size, 34)))
            .frame(width: ListColumn.grouped(typeSize).mark)
    }
}

/// A settings row label: icon, title, trailing value. At accessibility text sizes the value goes
/// under the title, as in iOS Settings, so the title never breaks mid-word.
struct SettingsRowLabel: View {
    let title: String
    let symbol: String
    let value: String?
    @Environment(\.dynamicTypeSize) private var typeSize

    init(_ title: String, symbol: String, value: String? = nil) {
        self.title = title
        self.symbol = symbol
        self.value = value
    }

    var body: some View {
        HStack(spacing: ListColumn.grouped(typeSize).gap) {
            SettingsIcon(symbol).foregroundStyle(Palette.label)
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 2) {
                    UnbrokenText(title).foregroundStyle(Palette.label)
                    if let value {
                        Text(verbatim: value).font(Typeface.rowTitle).foregroundStyle(Palette.label2)
                    }
                }
            } else {
                Text(verbatim: title).font(Typeface.rowTitle).foregroundStyle(Palette.label)
                if let value {
                    Spacer(minLength: 8)
                    Text(verbatim: value).font(Typeface.rowTitle).foregroundStyle(Palette.label2).lineLimit(1)
                }
            }
        }
    }
}

/// A row that opens a web page: the label, then the system's disclosure chevron.
struct SettingsLinkRow: View {
    let title: String
    let symbol: String
    let url: String
    @Environment(\.openURL) private var openURL

    init(_ title: String, symbol: String, url: String) {
        self.title = title
        self.symbol = symbol
        self.url = url
    }

    var body: some View {
        Button {
            if let url = URL(string: url) { openURL(url) }
        } label: {
            HStack {
                SettingsRowLabel(title, symbol: symbol)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Palette.label3)
                    .accessibilityHidden(true)
            }
        }
    }
}

/// Text that never breaks inside a word: when the longest word is wider than the line, the whole
/// text shrinks (to half its size at most) until that word fits, then wraps between words.
struct UnbrokenText: View {
    let text: String
    let style: UIFont.TextStyle
    let weight: Font.Weight
    let alignment: Alignment
    @State private var width: CGFloat = 0
    /// Read so a live text size change redraws the text at the new size.
    @Environment(\.dynamicTypeSize) private var typeSize

    init(_ text: String, style: UIFont.TextStyle = .body, weight: Font.Weight = .regular, alignment: Alignment = .leading) {
        self.text = text
        self.style = style
        self.weight = weight
        self.alignment = alignment
    }

    var body: some View {
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(typeSize))
        let base = UIFont.preferredFont(forTextStyle: style, compatibleWith: traits).pointSize
        let measure = UIFont.systemFont(ofSize: base, weight: weight == .semibold ? .semibold : weight == .bold ? .bold : .regular)
        let longest = text.split(whereSeparator: \.isWhitespace)
            .map { (String($0) as NSString).size(withAttributes: [.font: measure]).width }
            .max() ?? 0
        let scale = width > 0 && longest > width ? max(0.5, (width - 1) / longest) : 1
        Text(verbatim: text)
            .font(.system(size: base * scale, weight: weight))
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: alignment)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }
}

/// An email address on one line: shrinks, then truncates in the middle; never hyphenated.
struct EmailText: View {
    let email: String

    init(_ email: String) {
        self.email = email
    }

    var body: some View {
        Text(verbatim: email)
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .truncationMode(.middle)
    }
}

/// A person's initials in a circle, growing with Dynamic Type up to twice its size.
struct InitialsBadge: View {
    let initials: String
    let size: CGFloat
    let background: ColorToken
    @ScaledMetric(relativeTo: .body) private var scale: CGFloat = 1

    /// Raised gray inside a row; white on the light grouped background (Account's header, which
    /// has no row).
    static let onGrouped = ColorToken(dark: RGBA(0x2C2C2E), light: RGBA(0xFFFFFF))

    init(_ initials: String, size: CGFloat, background: ColorToken = Palette.surfaceRaised) {
        self.initials = initials
        self.size = size
        self.background = background
    }

    var body: some View {
        let size = size * min(scale, 2)
        Text(verbatim: initials)
            .font(.system(size: size * 0.38, weight: .semibold))
            .foregroundStyle(Palette.label)
            .frame(width: size, height: size)
            .background(background, in: .circle)
            .accessibilityHidden(true)
    }

    /// The first letters of a name's first two words ("Ada Lovelace" is "AL"); "?" for no name.
    static func initials(of name: String) -> String {
        let letters = name.split(separator: " ").prefix(2).compactMap(\.first).map(String.init).joined()
        return letters.isEmpty ? "?" : letters.uppercased()
    }
}

/// A team avatar that grows with Dynamic Type (up to twice its size).
struct ScaledTeamAvatar: View {
    let name: String
    let colorHex: String?
    let glyph: String?
    let size: CGFloat
    @ScaledMetric(relativeTo: .body) private var scale: CGFloat = 1

    var body: some View {
        TeamAvatar(name: name, colorHex: colorHex, glyph: glyph, size: size * min(scale, 2))
    }
}

/// A button whose label never dims: at rest it draws nothing, while held it draws the pressed
/// wash behind the label in a continuous rounded rectangle.
struct PressFillButtonStyle: ButtonStyle {
    var cornerRadius: CGFloat = 8

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(Palette.fillPressed)
                    .opacity(configuration.isPressed ? 1 : 0)
            }
    }
}
