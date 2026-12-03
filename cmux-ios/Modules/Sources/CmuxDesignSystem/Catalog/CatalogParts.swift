import SwiftUI

/// One section of the catalog: its title, a line about its rule, then its groups.
struct CatalogSection<Content: View>: View {
    let title: String
    let note: String?
    let content: Content

    init(_ title: String, note: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.note = note
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xxl) {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                Text(title)
                    .font(Typeface.heroTitle)
                    .foregroundStyle(Palette.label)
                    .accessibilityAddTraits(.isHeader)
                if let note {
                    Text(note).font(Typeface.rowSubtitle).foregroundStyle(Palette.label2)
                }
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A titled group inside a section.
struct CatalogGroup<Content: View>: View {
    let title: String
    let source: String?
    let content: Content

    /// - Parameter source: Where the group's values live, when it is not the core token files.
    init(_ title: String, source: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.source = source
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
                Text(title)
                    .font(Typeface.sheetTitle)
                    .foregroundStyle(Palette.label)
                    .accessibilityAddTraits(.isHeader)
                if let source { CatalogCaption(source) }
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A specimen's caption: its name and numbers, in the small monospaced role.
struct CatalogCaption: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(verbatim: text)
            .font(Typeface.diffGutter)
            .foregroundStyle(Palette.label2)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// A specimen with its caption under it.
struct CatalogSpecimen<Content: View>: View {
    let caption: String
    let alignment: HorizontalAlignment
    let content: Content

    init(_ caption: String, alignment: HorizontalAlignment = .leading, @ViewBuilder content: () -> Content) {
        self.caption = caption
        self.alignment = alignment
        self.content = content()
    }

    var body: some View {
        VStack(alignment: alignment, spacing: 6) {
            content
            CatalogCaption(caption)
        }
    }
}

/// A name and its value on one line.
struct CatalogValueRow: View {
    let name: String
    let value: String

    init(_ name: String, _ value: String) {
        self.name = name
        self.value = value
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
            Text(verbatim: name).font(Typeface.code).foregroundStyle(Palette.label)
            Spacer(minLength: Spacing.s)
            Text(verbatim: value).font(Typeface.code).foregroundStyle(Palette.label2)
        }
        .accessibilityElement(children: .combine)
    }
}

/// A panel that stands in for a screen's ground, so a specimen sits on what it sits on in the app.
struct CatalogPanel<Content: View>: View {
    let ground: ColorToken
    let padding: CGFloat
    let content: Content

    init(ground: ColorToken = Palette.bg, padding: CGFloat = 0, @ViewBuilder content: () -> Content) {
        self.ground = ground
        self.padding = padding
        self.content = content()
    }

    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(ground, in: .rect(cornerRadius: Radius.card, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                    .strokeBorder(Palette.separator, lineWidth: Sizing.hairline)
            }
            .clipShape(.rect(cornerRadius: Radius.card, style: .continuous))
    }
}

/// A row hairline that starts at a list's text column.
struct CatalogSeparator: View {
    let leading: CGFloat
    let trailing: CGFloat

    init(leading: CGFloat, trailing: CGFloat = ListRowMetrics.separatorTrailing) {
        self.leading = leading
        self.trailing = trailing
    }

    var body: some View {
        Rectangle()
            .fill(Palette.separator)
            .frame(height: Sizing.hairline)
            .padding(.leading, leading)
            .padding(.trailing, trailing)
            .accessibilityHidden(true)
    }
}

/// One color: its swatch, its name, and its value in the appearance the page is drawn in.
struct CatalogSwatch: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    let name: String
    let token: ColorToken

    var body: some View {
        let value = token.value(dark: colorScheme == .dark, highContrast: contrast == .increased)
        HStack(spacing: Spacing.m) {
            RoundedRectangle(cornerRadius: Radius.avatar, style: .continuous)
                .fill(token)
                .frame(width: 40, height: 40)
                .overlay {
                    RoundedRectangle(cornerRadius: Radius.avatar, style: .continuous)
                        .strokeBorder(Palette.separator, lineWidth: Sizing.hairline)
                }
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                Text(verbatim: name)
                    .font(Typeface.meta.weight(.medium))
                    .foregroundStyle(Palette.label)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                CatalogCaption(value.hexString)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// A grid of swatches, two or more to a line.
struct CatalogSwatchGrid: View {
    let tokens: [(name: String, token: ColorToken)]

    var body: some View {
        LazyVGrid(columns: CatalogFormat.columns(minimum: 150), alignment: .leading, spacing: Spacing.m) {
            ForEach(tokens, id: \.name) { entry in
                CatalogSwatch(name: entry.name, token: entry.token)
            }
        }
    }
}

enum CatalogFormat {
    /// A point value without a trailing ".0".
    static func points(_ value: CGFloat) -> String {
        Double(value).formatted(.number.precision(.fractionLength(0...2)))
    }

    /// A duration in seconds.
    static func seconds(_ duration: Duration) -> String {
        let value = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        return "\(value.formatted(.number.precision(.fractionLength(0...2)))) s"
    }

    static func columns(minimum: CGFloat) -> [GridItem] {
        [GridItem(.adaptive(minimum: minimum), spacing: Spacing.m, alignment: .topLeading)]
    }
}
