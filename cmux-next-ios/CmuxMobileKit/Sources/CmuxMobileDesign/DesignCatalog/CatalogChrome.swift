#if os(iOS) && DEBUG
import SwiftUI

// The catalog's own frame: a titled group per state family and a caption under each state, so every
// screenshot names what it shows. View code only.

/// A titled block of one section; its `id` is the deep link's `group=`.
struct CatalogGroup<Content: View>: View {
    let id: String
    let title: String
    var note: String?
    let t: CatalogTokens
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title)
                    .catalogType(.sectionHeader, t.direction)
                    .foregroundStyle(t.label2)
                if let note {
                    Text(verbatim: note)
                        .font(.caption)
                        .foregroundStyle(t.label3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
        .id(id)
    }
}

/// One state: the component, then its state name.
struct StateCell<Content: View>: View {
    let state: String
    let t: CatalogTokens
    var alignment: HorizontalAlignment = .leading
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: alignment, spacing: 6) {
            content()
            Text(verbatim: state)
                .font(.caption2.monospaced())
                .foregroundStyle(t.label3)
        }
    }
}

/// A two-column grid of states that wraps on narrow phones and at large text sizes.
struct StateGrid<Content: View>: View {
    var minimum: CGFloat = 150
    @ViewBuilder let content: () -> Content

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: minimum), spacing: 16, alignment: .topLeading)],
                  alignment: .leading, spacing: 16) {
            content()
        }
    }
}

extension View {
    /// The direction's control material: A draws Liquid Glass (interactive for controls); B and Reduce
    /// Transparency draw an opaque surface with its rim. Increase Contrast adds the 1 pt `cardStroke`.
    func catalogGlass<S: InsettableShape>(_ shape: S, _ t: CatalogTokens, interactive: Bool = false) -> some View {
        modifier(CatalogGlass(shape: shape, t: t, interactive: interactive))
    }

    /// An opaque card: `card` ground, the direction's radius, `cardStroke` rim.
    func catalogCard(_ t: CatalogTokens, fill: Color? = nil) -> some View {
        let shape = RoundedRectangle(cornerRadius: t.radiusCard, style: .continuous)
        return background(fill ?? t.card, in: shape)
            .overlay(shape.strokeBorder(t.cardStroke, lineWidth: t.highContrast ? 1 : t.hairline))
    }
}

private struct CatalogGlass<S: InsettableShape>: ViewModifier {
    let shape: S
    let t: CatalogTokens
    let interactive: Bool

    func body(content: Content) -> some View {
        if t.drawsGlass {
            content
                .glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
                .overlay {
                    if t.highContrast { shape.strokeBorder(t.cardStroke, lineWidth: 1) }
                }
        } else {
            content
                .background(t.isB ? t.surface : t.surface, in: shape)
                .overlay(shape.strokeBorder(t.isB ? t.separator : t.cardStroke, lineWidth: t.highContrast ? 1 : t.hairline))
        }
    }
}

/// A backdrop with some contrast, so glass shows what it does: stripes of label and team colour.
struct CatalogBackdrop: View {
    let t: CatalogTokens

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(CatalogColors.team.prefix(7).enumerated()), id: \.offset) { _, entry in // visible-only: a fixed catalog sample of at most 30 items
                t.color(entry.1).opacity(0.55)
            }
        }
        .overlay(alignment: .leading) {
            Text(verbatim: "Content scrolls under glass")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(t.label)
                .padding(.leading, 12)
        }
    }
}
#endif
