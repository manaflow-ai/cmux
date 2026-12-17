#if os(iOS)
import CmuxMobileDesign
import SwiftUI

/// Everything the session referenced (SPEC 11.2-11.4): files, folders and
/// links parsed from the output, filtered by chips, each opening a preview.
struct ArtifactsSheet: View {
    @Bindable var model: TerminalModel
    @State private var filter: Filter = .all
    @Environment(\.dismiss) private var dismiss

    enum Filter: String, CaseIterable, Identifiable {
        case all = "All", files = "Files", folders = "Folders", images = "Images", videos = "Videos", code = "Code", links = "Links"
        var id: String { rawValue }

        func includes(_ kind: TerminalArtifact.Kind) -> Bool {
            switch self {
            case .all: true
            case .files: ![.directory, .link].contains(kind)
            case .folders: kind == .directory
            case .images: kind == .image
            case .videos: kind == .video
            case .code: [.code, .html, .markdown, .text].contains(kind)
            case .links: kind == .link
            }
        }

        /// The chip's name, in the reader's language (the raw value stays the English id).
        var title: String {
            switch self {
            case .all: String(localized: "All", bundle: .module)
            case .files: String(localized: "Files", bundle: .module)
            case .folders: String(localized: "Folders", bundle: .module)
            case .images: String(localized: "Images", bundle: .module)
            case .videos: String(localized: "Videos", bundle: .module)
            case .code: String(localized: "Code", bundle: .module)
            case .links: String(localized: "Links", bundle: .module)
            }
        }

        /// The empty state's title: the generic one only for All (P3).
        var emptyTitle: String {
            switch self {
            case .all: String(localized: "Nothing referenced", bundle: .module)
            case .files: String(localized: "No files", bundle: .module)
            case .folders: String(localized: "No folders", bundle: .module)
            case .images: String(localized: "No images", bundle: .module)
            case .videos: String(localized: "No videos", bundle: .module)
            case .code: String(localized: "No code", bundle: .module)
            case .links: String(localized: "No links", bundle: .module)
            }
        }
    }

    /// Count per filter, in one pass over the artifacts (the sheet is fed live by the terminal).
    static func counts(_ artifacts: [TerminalArtifact]) -> [Filter: Int] {
        var byKind: [TerminalArtifact.Kind: Int] = [:]
        for artifact in artifacts { byKind[artifact.kind, default: 0] += 1 }
        var counts: [Filter: Int] = [:]
        for filter in Filter.allCases {
            counts[filter] = byKind.reduce(0) { $0 + (filter.includes($1.key) ? $1.value : 0) }
        }
        return counts
    }

    var body: some View {
        // Derived once per body: the shown items and the chip counts. All, then every filter
        // with items (and the selected one, so it never vanishes under the finger).
        let artifacts = model.artifacts
        let shown = artifacts.filter { filter.includes($0.kind) }.sorted { $0.order > $1.order }
        let counts = Self.counts(artifacts)
        let chipFilters = Filter.allCases.filter { $0 == .all || $0 == filter || (counts[$0] ?? 0) > 0 }
        return NavigationStack(path: $model.artifactPath) {
            VStack(spacing: 0) {
                // Wholly below the navigation bar: a negative top padding put the chips'
                // top 5 pt inside the bar, where iOS 27.3 draws the bar's background over them.
                chips(chipFilters, counts: counts)
                    .padding(.top, 4)
                    .padding(.bottom, 4)
                List {
                    ForEach(shown) { artifact in
                        NavigationLink(value: artifact) { ArtifactRow(artifact: artifact) }
                    }
                }
                .listStyle(.plain)
                .overlay {
                    if shown.isEmpty {
                        ContentUnavailableView(filter.emptyTitle, systemImage: "doc.text.magnifyingglass",
                                               description: Text("Files, folders and links that appear in the terminal show up here.", bundle: .module))
                    }
                }
            }
            .navigationTitle(Text("Files and Links", bundle: .module))
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: TerminalArtifact.self) { artifact in
                ArtifactPreview(artifact: artifact, source: model.artifactSource, showSource: $model.previewShowsSource)
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(String(localized: "Done", bundle: .module), systemImage: "checkmark", role: .confirm) { dismiss() }
                }
            }
        }
    }

    /// Directly under the title, edge to edge, scrolling with a 16 pt
    /// leading inset (P2). Every chip shows its count.
    private func chips(_ chipFilters: [Filter], counts: [Filter: Int]) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(chipFilters) { item in
                    let selected = filter == item
                    Button {
                        withAnimation(.snappy.unlessReduceMotion) { filter = item }
                    } label: {
                        Text(verbatim: "\(item.title) \(counts[item] ?? 0)")
                            .font(.subheadline.weight(.medium))
                            .monospacedDigit()
                            .padding(.horizontal, 14)
                            // At least 34 pt, taller with larger text (a fixed height let the
                            // text spill out of the capsule at the accessibility sizes).
                            .padding(.vertical, 6)
                            .frame(minHeight: 34)
                            .cmuxMobilePressBackground(Color.primary.opacity(selected ? 0.16 : 0.06), in: .capsule)
                            .contentShape(.capsule)
                    }
                    .buttonStyle(.cmuxPressFillInLabel)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier("artifacts.filter.\(item.rawValue.lowercased())")
                }
            }
        }
        .contentMargins(.horizontal, 16, for: .scrollContent)
        .scrollIndicators(.hidden)
        .foregroundStyle(.primary)
        .sensoryFeedback(.selection, trigger: filter)
        .fixedSize(horizontal: false, vertical: true)
    }
}
#endif
