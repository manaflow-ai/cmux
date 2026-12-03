import SwiftUI

/// Every token and component of the design system on one scrolling page, each in every state.
///
/// It is the review surface for the app's look: shown inside Settings in DEBUG builds, and
/// screenshotted in light and dark. The chips at the top show one section at a time; a launch
/// argument can open a section directly with `DesignCatalog(section: "buttons")`.
///
/// Section ids: `colors`, `type`, `metrics`, `buttons`, `marks`, `rows`, `states`, `motion`.
public struct DesignCatalog: View {
    /// The catalog's sections, in page order.
    public enum Section: String, CaseIterable, Identifiable, Sendable {
        case colors, type, metrics, buttons, marks, rows, states, motion

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .colors: "Colors"
            case .type: "Type"
            case .metrics: "Metrics"
            case .buttons: "Buttons"
            case .marks: "Marks"
            case .rows: "Rows"
            case .states: "States"
            case .motion: "Motion"
            }
        }
    }

    @State private var selection: Section?
    @State private var toast: Toast?

    /// - Parameter section: A section id; the page shows only that section. Nil, or an id the
    ///   catalog does not have, shows every section.
    public init(section: String? = nil) {
        _selection = State(initialValue: section.flatMap { Section(rawValue: $0.lowercased()) })
    }

    public var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Spacing.xxxl) {
                ForEach(selection.map { [$0] } ?? Section.allCases) { section in
                    content(of: section)
                        .accessibilityIdentifier("designCatalog.section.\(section.id)")
                }
            }
            .padding(.horizontal, Spacing.xl)
            .padding(.top, Spacing.s)
            .padding(.bottom, Spacing.xxxl)
        }
        .safeAreaInset(edge: .top, spacing: 0) { sectionChips }
        .background(Palette.bg)
        .navigationTitle("Design System")
        .navigationBarTitleDisplayMode(.inline)
        .toast($toast)
        .accessibilityIdentifier("designCatalog")
    }

    private var sectionChips: some View {
        ScrollView(.horizontal) {
            HStack(spacing: Spacing.s) {
                Chip("All", isSelected: selection == nil) { selection = nil }
                    .accessibilityIdentifier("designCatalog.chip.all")
                ForEach(Section.allCases) { section in
                    Chip(section.title, isSelected: selection == section) { selection = section }
                        .accessibilityIdentifier("designCatalog.chip.\(section.id)")
                }
            }
            .padding(.horizontal, Spacing.xl)
            .padding(.vertical, Spacing.xs)
        }
        .scrollIndicators(.hidden)
        .background(Palette.bg)
    }

    @ViewBuilder
    private func content(of section: Section) -> some View {
        switch section {
        case .colors: CatalogColors()
        case .type: CatalogType()
        case .metrics: CatalogMetrics()
        case .buttons: CatalogButtons()
        case .marks: CatalogMarks()
        case .rows: CatalogRows(toast: $toast)
        case .states: CatalogStates()
        case .motion: CatalogMotion()
        }
    }
}
