import Foundation

/// The browser's filter chips (SPEC 11.3), shared by the terminal and agent sessions.
public enum ArtifactFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "All", files = "Files", folders = "Folders", images = "Images", videos = "Videos",
         documents = "Documents", code = "Code", links = "Links"
    public var id: String { rawValue }

    /// The chip's name in the phone's language (`rawValue` stays the stable English id).
    public var title: String {
        switch self {
        case .all: String(localized: "All", bundle: .module)
        case .files: String(localized: "Files", bundle: .module)
        case .folders: String(localized: "Folders", bundle: .module)
        case .images: String(localized: "Images", bundle: .module)
        case .videos: String(localized: "Videos", bundle: .module)
        case .documents: String(localized: "Documents", bundle: .module)
        case .code: String(localized: "Code", bundle: .module)
        case .links: String(localized: "Links", bundle: .module)
        }
    }

    public func includes(_ kind: TerminalArtifact.Kind) -> Bool {
        switch self {
        case .all: true
        case .files: ![.directory, .link].contains(kind)
        case .folders: kind == .directory
        case .images: kind == .image
        case .videos: kind == .video || kind == .audio
        case .documents: [.html, .markdown, .pdf, .text, .document].contains(kind)
        case .code: kind == .code
        case .links: kind == .link
        }
    }

    /// Count per filter, in one pass over the artifacts (chips show them every body).
    public static func counts(_ artifacts: [TerminalArtifact]) -> [ArtifactFilter: Int] {
        var byKind: [TerminalArtifact.Kind: Int] = [:]
        for artifact in artifacts { byKind[artifact.kind, default: 0] += 1 }
        var counts: [ArtifactFilter: Int] = [:]
        for filter in allCases {
            counts[filter] = byKind.reduce(0) { $0 + (filter.includes($1.key) ? $1.value : 0) }
        }
        return counts
    }
}

#if os(iOS)
import CmuxMobileDesign
import CmuxTelemetryUplink
import SwiftUI

/// Navigation and view state of one artifacts browser (the demo driver sets it too).
@MainActor
@Observable
public final class ArtifactsBrowserState {
    public var path: [TerminalArtifact] = []
    public var filter: ArtifactFilter = .all
    public var showSource = false
    public var grid = false

    public init() {}
}

/// Everything a session referenced, filtered by chips, as a list or a
/// ChatGPT Library style grid; each item opens its best preview. Owns its
/// navigation stack (present it in a sheet).
public struct ArtifactsBrowser: View {
    let title: String
    let artifacts: [TerminalArtifact]
    let source: any ArtifactSource
    let emptyMessage: String
    @Bindable var state: ArtifactsBrowserState
    @Environment(\.dismiss) private var dismiss

    public init(title: String, artifacts: [TerminalArtifact], source: any ArtifactSource, state: ArtifactsBrowserState,
                emptyMessage: String) {
        self.title = title
        self.artifacts = artifacts
        self.source = source
        self.state = state
        self.emptyMessage = emptyMessage
    }

    /// Pauses web snapshots while the grid moves (not observed: no body work per scroll frame).
    @State private var gridMotion = ArtifactGridMotion()

    public var body: some View { screenBody.tracksFeatureUsage(.files) }

    private var screenBody: some View {
        // Derived once per body: the shown items, the chip counts and which chips appear.
        let shown = artifacts.filter { state.filter.includes($0.kind) }.sorted { $0.order > $1.order }
        let counts = ArtifactFilter.counts(artifacts)
        let filters = ArtifactFilter.allCases.filter { $0 == .all || (counts[$0] ?? 0) > 0 }
        return NavigationStack(path: $state.path) {
            Group {
                if state.grid {
                    ScrollView {
                        // Two square tiles across a phone; a wider screen (an unfolded foldable) adds columns.
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 160, maximum: 240), spacing: 8)], spacing: 8) {
                            ForEach(shown) { artifact in
                                NavigationLink(value: artifact) { ArtifactTile(artifact: artifact, source: source) }
                                    .buttonStyle(.cmuxPressFill)
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.bottom, 20)
                    }
                    .onScrollGeometryChange(for: CGFloat.self, of: { $0.contentOffset.y }) { _, _ in gridMotion.moved() }
                    .onDisappear { gridMotion.stop() }
                } else {
                    List {
                        ForEach(shown) { artifact in
                                NavigationLink(value: artifact) { ArtifactRow(artifact: artifact) }
                                    .contextMenu {
                                        Button(String(localized: "Copy Path", bundle: .module), systemImage: "doc.on.doc") { UIPasteboard.general.string = artifact.reference }
                                    }
                                    .swipeActions(edge: .trailing) {
                                        Button(String(localized: "Copy Path", bundle: .module), systemImage: "doc.on.doc") { UIPasteboard.general.string = artifact.reference }
                                            .tint(Color(uiColor: .systemGray))
                                    }
                            }
                    }
                    .listStyle(.plain)
                }
            }
            // One chip row above both layouts, so it sits at the same y in list and grid: the list's
            // top bar, so the rows under it take the system's scroll edge (no material strip).
            .safeAreaBar(edge: .top, spacing: 0) {
                chips(filters, counts: counts).padding(.horizontal, 20)
            }
            .overlay {
                if shown.isEmpty {
                    ContentUnavailableView(String(localized: "Nothing referenced", bundle: .module), systemImage: "doc.text.magnifyingglass",
                                           description: Text(emptyMessage))
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: TerminalArtifact.self) { artifact in
                ArtifactPreview(artifact: artifact, source: source, showSource: $state.showSource)
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(state.grid ? String(localized: "List", bundle: .module) : String(localized: "Grid", bundle: .module), systemImage: state.grid ? "list.bullet" : "square.grid.2x2") {
                        withAnimation(.snappy.unlessReduceMotion) { state.grid.toggle() }
                    }
                    .accessibilityIdentifier("artifacts.layout")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(String(localized: "Done", bundle: .module), systemImage: "checkmark", role: .confirm) { dismiss() }
                }
            }
        }
    }

    private func chips(_ filters: [ArtifactFilter], counts: [ArtifactFilter: Int]) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(filters) { item in
                    let count = counts[item] ?? 0
                    Button {
                        withAnimation(.snappy.unlessReduceMotion) { state.filter = item }
                    } label: {
                        Text(item == .all ? String(localized: "All \(count)", bundle: .module) : item.title)
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 6)
                            .frame(minHeight: 34)
                            .cmuxMobilePressBackground(Color.primary.opacity(state.filter == item ? 0.16 : 0.06), in: .capsule)
                            // 44 pt target around the 34 pt capsule.
                            .frame(minHeight: 44)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.cmuxPressFillInLabel)
                    .accessibilityAddTraits(state.filter == item ? .isSelected : [])
                }
            }
            .padding(.vertical, 1)
        }
        .scrollIndicators(.hidden)
        .trailingOverflowFade(width: 24)
        .textCase(nil)
        .foregroundStyle(.primary)
        .sensoryFeedback(.selection, trigger: state.filter)
    }
}

/// One referenced item: type glyph, name, then how it was referenced (or its path).
public struct ArtifactRow: View {
    let artifact: TerminalArtifact

    public init(artifact: TerminalArtifact) {
        self.artifact = artifact
    }

    public var body: some View {
        HStack(spacing: 12) {
            Image(systemName: artifact.systemImage)
                .font(.system(size: 18))
                .foregroundStyle(artifact.kind == .directory ? Color.secondary : Color.primary)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(artifact.name).font(.body).lineLimit(1)
                HStack(spacing: 4) {
                    if let detail = artifact.detail, !detail.isEmpty {
                        Text(detail).foregroundStyle(.secondary)
                        Text(verbatim: "·").foregroundStyle(.tertiary)
                    }
                    Text(artifact.reference + (artifact.line.map { ":\($0)" } ?? ""))
                        .foregroundStyle(.secondary)
                        .truncationMode(.middle)
                }
                .font(.footnote)
                .lineLimit(1)
            }
        }
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
    }
}

/// A 1:1 grid tile (SPEC 11.3): image thumbnails, a glyph card otherwise.
/// Whether the thumbnail grid is moving: any offset change starts it, and the grid rests once
/// its offset stayed still for a few frames.
@MainActor
final class ArtifactGridMotion {
    private var rest: Task<Void, Never>?

    func moved() {
        HTMLSnapshotter.setPaused(true)
        rest?.cancel()
        // A rest threshold, not synchronization: about 6 frames without a new offset.
        rest = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled else { return }
            HTMLSnapshotter.setPaused(false)
        }
    }

    func stop() {
        rest?.cancel()
        rest = nil
        HTMLSnapshotter.setPaused(false)
    }
}

struct ArtifactTile: View {
    let artifact: TerminalArtifact
    let source: any ArtifactSource
    /// Starts from this Mac/account's cache, so a tile scrolled back into
    /// view draws its own thumbnail immediately.
    @State private var thumbnail: ArtifactThumbnail?
    @Environment(\.displayScale) private var displayScale

    var cacheTaskID: String {
        // Uncached sources still need a new task after an edit. An empty
        // owner keeps that discriminator without enabling shared caching.
        ArtifactMemo<ArtifactThumbnail>.key(artifact, scope: source.thumbnailCacheScope ?? "") as String
    }

    init(artifact: TerminalArtifact, source: any ArtifactSource) {
        self.artifact = artifact
        self.source = source
        _thumbnail = State(initialValue: ArtifactThumbnail.cache.cached(artifact, scope: source.thumbnailCacheScope) ?? nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Color.clear
                .aspectRatio(1, contentMode: .fit)
                .overlay { preview }
                .background(Color(uiColor: .secondarySystemBackground))
                .clipShape(.rect(cornerRadius: 16, style: .continuous))
            // The type glyph sits in the footer, next to the name, never on the content.
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Image(systemName: artifact.systemImage)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(artifact.name).font(.footnote).lineLimit(2)
            }
            if let detail = artifact.detail, !detail.isEmpty {
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .accessibilityElement(children: .combine)
        // MEM-CAP: a lazy grid keeps a tile's state after it scrolls away, so each tile held its
        // decoded picture for as long as the browser was open: 1,000 image tiles scrolled
        // through held 1,000 pictures past the cache's 32 MB. A tile off screen lets its picture
        // go (the cache keeps the recent ones, capped) and takes it back from the cache before it
        // draws again, so the pictures held are the ones on screen plus the cache.
        .onAppear {
            if thumbnail == nil, artifact.kind != .link,
               let cached = ArtifactThumbnail.cache.cached(artifact, scope: source.thumbnailCacheScope) {
                thumbnail = cached
            }
        }
        .onDisappear { thumbnail = nil }
        // Keyed as the cache is: a new order keeps the thumbnail, an edit makes a new one.
        .task(id: cacheTaskID) {
            guard artifact.kind != .link else { return }
            // SwiftUI may retain a tile while its source changes from Mac A to
            // Mac B. Discard the old visible image before looking up B's key.
            thumbnail = nil
            if let cached = ArtifactThumbnail.cache.cached(artifact, scope: source.thumbnailCacheScope) {
                thumbnail = cached
                return
            }
            let made = await ArtifactThumbnail.cache.thumbnail(for: artifact, source: source, scale: displayScale)
            if !Task.isCancelled { thumbnail = made }
        }
    }

    /// The real thing when it renders (picture or excerpt); a link's domain; the type icon otherwise.
    @ViewBuilder private var preview: some View {
        switch thumbnail {
        case .picture(let image)?:
            Image(uiImage: image).resizable().scaledToFill()
        case .excerpt(let text)?:
            Text(text)
                .font(.system(size: 8, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(TerminalArtifact.thumbnailExcerptLines)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(10)
                .dynamicTypeSize(.large)
                .accessibilityHidden(true)
        case nil:
            if artifact.kind == .link, let host = URL(string: artifact.reference)?.host() {
                // No page fetch for a thumbnail: the domain under a link glyph.
                VStack(spacing: 8) {
                    Image(systemName: "globe")
                        .font(.system(size: 26))
                        .foregroundStyle(.secondary)
                    Text(host.hasPrefix("www.") ? String(host.dropFirst(4)) : host)
                        .font(.footnote.weight(.semibold))
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                        .minimumScaleFactor(0.7)
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                }
                .padding(12)
                .accessibilityHidden(true)
            } else {
                Image(systemName: artifact.systemImage)
                    .font(.system(size: 28))
                    .foregroundStyle(.secondary)
            }
        }
    }
}
#endif
