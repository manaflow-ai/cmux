#if os(iOS) && DEBUG
import SwiftUI

/// `cmux-dev://design-catalog?section=SECTION&group=GROUP`: opens the Design Catalog (DEV builds), on a
/// section and scrolled to one of its groups. Both parameters are optional.
public struct DesignCatalogLink: Hashable, Sendable {
    public static let scheme = "cmux-dev"
    public static let host = "design-catalog"

    public var section: DesignCatalogSection?
    public var group: String?

    public init(section: DesignCatalogSection? = nil, group: String? = nil) {
        self.section = section
        self.group = group
    }

    /// nil for any other URL, an unknown section, or a group the section does not have.
    public init?(url: URL) {
        guard url.scheme?.lowercased() == Self.scheme, url.host?.lowercased() == Self.host,
              url.path.isEmpty || url.path == "/",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        var section: DesignCatalogSection?
        var group: String?
        for item in components.queryItems ?? [] {
            switch item.name {
            case "section":
                guard let value = item.value, let named = DesignCatalogSection(rawValue: value) else { return nil }
                section = named
            case "group":
                guard let value = item.value, !value.isEmpty else { return nil }
                group = value
            default:
                return nil
            }
        }
        if let group {
            guard let section, section.groups.contains(group) else { return nil }
        }
        self.init(section: section, group: group)
    }
}

/// The catalog's pages: tokens first, then components (DESIGN-SYSTEM.md §3, §4).
public enum DesignCatalogSection: String, CaseIterable, Identifiable, Sendable {
    case overview, color, type, layout, motion, icons
    case buttons, bars, rows, cards, tabgrid, chips, composer, transcript, terminal, notices, states,
         onboarding, inputs, sheets, switches

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .overview: "Overview"
        case .color: "Colour"
        case .type: "Type"
        case .layout: "Spacing, Radii, Glass"
        case .motion: "Motion and Haptics"
        case .icons: "Icons"
        case .buttons: "Buttons"
        case .bars: "Toolbar and Tab Bar"
        case .rows: "Rows and Settings"
        case .cards: "Transcript Cards"
        case .tabgrid: "Tab-Grid Cards"
        case .chips: "Chips, Badges, Marks"
        case .composer: "Composer"
        case .transcript: "Chat and Transcript"
        case .terminal: "Terminal Chrome"
        case .notices: "Toasts and Banners"
        case .states: "Empty, Loading, Error"
        case .onboarding: "Onboarding"
        case .inputs: "Search and Code Entry"
        case .sheets: "Sheet and Menu"
        case .switches: "Switches Page"
        }
    }

    var symbol: String {
        switch self {
        case .overview: "rectangle.on.rectangle"
        case .color: "paintpalette"
        case .type: "textformat"
        case .layout: "square.grid.3x3"
        case .motion: "waveform.path"
        case .icons: "star.square.on.square"
        case .buttons: "capsule"
        case .bars: "menubar.rectangle"
        case .rows: "list.bullet"
        case .cards: "rectangle.stack"
        case .tabgrid: "square.grid.2x2"
        case .chips: "tag"
        case .composer: "text.bubble"
        case .transcript: "bubble.left.and.bubble.right"
        case .terminal: "terminal"
        case .notices: "bell.badge"
        case .states: "tray"
        case .onboarding: "hand.wave"
        case .inputs: "magnifyingglass"
        case .sheets: "rectangle.bottomhalf.inset.filled"
        case .switches: "switch.2"
        }
    }

    /// The `group=` ids of the page, top to bottom (the capture script walks them).
    public var groups: [String] {
        switch self {
        case .overview: ["screen"]
        case .color: ["grounds", "fills", "text", "status", "agent", "code", "team", "terminal"]
        case .type: ["titles", "text", "mono", "rules"]
        case .layout: ["spacing", "radii", "elevation", "glass"]
        case .motion: ["durations", "springs", "haptics"]
        case .icons: ["symbols", "rules"]
        case .buttons: ["primary", "secondary", "text", "destructive", "circle", "fab"]
        case .bars: ["toolbar", "scrolled"]
        case .rows: ["gutter", "chief", "workspace", "settings", "toggle"]
        case .cards: ["collapsed", "running", "needs", "failed"]
        case .tabgrid: ["default", "states", "loading"]
        case .chips: ["chips", "badges", "dots", "spinner", "avatars"]
        case .composer: ["empty", "typing", "attachments", "sending", "offline"]
        case .transcript: ["turn", "code", "diff", "failed"]
        case .terminal: ["connected", "reconnecting", "altscreen"]
        case .notices: ["toasts", "banners"]
        case .states: ["empty", "loading", "failed", "offline"]
        case .onboarding: ["page", "loading"]
        case .inputs: ["search", "code"]
        case .sheets: ["sheet", "menu", "presented"]
        case .switches: ["page"]
        }
    }
}

extension View {
    /// Presents the Design Catalog when the app opens `cmux-dev://design-catalog…` (DEV builds).
    public func designCatalogLink() -> some View { modifier(DesignCatalogPresenter()) }
}

private struct DesignCatalogPresenter: ViewModifier {
    @State private var link: DesignCatalogLink?

    func body(content: Content) -> some View {
        content
            .onOpenURL { url in
                if let opened = DesignCatalogLink(url: url) { link = opened }
            }
            // Test hook (DEBUG only, as RootView's): a launch handed `CMUX_MOBILE_OPEN_URL` opens it as the
            // system would, without the "Open in" prompt `simctl openurl` puts up. The capture scripts use it.
            .onAppear {
                if link == nil, let text = ProcessInfo.processInfo.environment["CMUX_MOBILE_OPEN_URL"],
                   let url = URL(string: text), let opened = DesignCatalogLink(url: url) {
                    link = opened
                }
            }
            .fullScreenCover(isPresented: Binding(get: { link != nil }, set: { if !$0 { link = nil } })) {
                if let link {
                    // A new link while open rebuilds the stack on its page, with no dismiss.
                    DesignCatalogScreen(link: link).id(link)
                }
            }
    }
}

/// The Design Catalog: every token and component of the design system plan in every state, in the
/// direction `devswitch.design.direction` names. Settings › Developer › Design Catalog, or the link.
public struct DesignCatalogScreen: View {
    @State private var path: [DesignCatalogSection]
    private let group: String?
    private let presented: Bool
    @Environment(\.dismiss) private var dismiss

    /// `presented`: shown as a cover (a close button); false inside Settings' own stack.
    public init(link: DesignCatalogLink = .init(), presented: Bool = true) {
        _path = State(initialValue: link.section.map { [$0] } ?? [])
        group = link.group
        self.presented = presented
    }

    public var body: some View {
        if presented, path.first == .bars {
            // The system bars need a root of their own (no stack around the TabView's stacks).
            CatalogBarsDemo(scrolled: group == "scrolled")
        } else if presented {
            NavigationStack(path: $path) {
                CatalogIndex()
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            Button { dismiss() } label: { Image(systemName: "xmark") }
                                .accessibilityLabel(Text(verbatim: "Close"))
                        }
                    }
                    .navigationDestination(for: DesignCatalogSection.self) { section in
                        CatalogSectionPage(section: section, group: section == path.first ? group : nil)
                    }
            }
        } else {
            CatalogIndex()
                .navigationDestination(for: DesignCatalogSection.self) { section in
                    CatalogSectionPage(section: section, group: nil)
                }
        }
    }
}

private struct CatalogIndex: View {
    var body: some View {
        CatalogTokensReader { t in
            List {
                Section {
                    CatalogDirectionPicker(t: t)
                } footer: {
                    Text(verbatim: "Flips devswitch.design.direction live. Link: cmux-dev://design-catalog?section=NAME&group=NAME")
                }
                Section {
                    ForEach(DesignCatalogSection.allCases.prefix(6)) { row($0) }
                } header: { Text(verbatim: "Tokens") }
                Section {
                    ForEach(DesignCatalogSection.allCases.dropFirst(6)) { row($0) }
                } header: { Text(verbatim: "Components") }
            }
            .navigationTitle(Text(verbatim: "Design Catalog"))
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private func row(_ section: DesignCatalogSection) -> some View {
        NavigationLink(value: section) {
            Label { Text(verbatim: section.title) } icon: { Image(systemName: section.symbol) }
        }
        .accessibilityIdentifier("designCatalog.\(section.rawValue)")
    }
}

/// The direction picker the index and every page's toolbar show.
struct CatalogDirectionPicker: View {
    @AppStorage(CatalogDirection.storageKey) private var stored = CatalogDirection.a.rawValue
    let t: CatalogTokens

    var body: some View {
        Picker(selection: Binding(get: { CatalogDirection(stored: stored) }, set: { stored = $0.rawValue })) {
            ForEach(CatalogDirection.allCases) { Text(verbatim: $0.title).tag($0) }
        } label: {
            Text(verbatim: "Direction")
        }
        .pickerStyle(.segmented)
        .accessibilityIdentifier("designCatalog.direction")
    }
}

/// One section: its groups in a scroll view, scrolled to `group` on arrival.
struct CatalogSectionPage: View {
    let section: DesignCatalogSection
    let group: String?
    @AppStorage(CatalogDirection.storageKey) private var stored = CatalogDirection.a.rawValue

    var body: some View {
        CatalogTokensReader { t in
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        CatalogSectionContent(section: section, group: group, t: t)
                    }
                    .padding(.bottom, 32)
                }
                .background(t.bg)
                .onAppear {
                    if let group { proxy.scrollTo(group, anchor: .top) }
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 0) {
                        Text(verbatim: section.title).font(.headline)
                        Text(verbatim: "Direction \(t.direction.title)")
                            .font(.caption2)
                            .foregroundStyle(t.label2)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        stored = (t.direction == .a ? CatalogDirection.b : .a).rawValue
                    } label: {
                        Text(verbatim: t.direction.short).font(.headline.monospaced())
                    }
                    .accessibilityLabel(Text(verbatim: "Switch direction"))
                }
            }
            // B: opaque ink chrome (solid bars); A: the system's glass, nothing set.
            .toolbarBackground(t.bg, for: .navigationBar)
            .toolbarBackgroundVisibility(t.isB ? .visible : .automatic, for: .navigationBar)
        }
    }
}

/// The page bodies, by section.
struct CatalogSectionContent: View {
    let section: DesignCatalogSection
    var group: String?
    let t: CatalogTokens

    var body: some View {
        switch section {
        case .overview: CatalogOverview(t: t)
        case .color: CatalogColorPage(t: t)
        case .type: CatalogTypePage(t: t)
        case .layout: CatalogLayoutPage(t: t)
        case .motion: CatalogMotionPage(t: t)
        case .icons: CatalogIconsPage(t: t)
        case .buttons: CatalogButtonsPage(t: t)
        case .bars: CatalogBarsPage(t: t)
        case .rows: CatalogRowsPage(t: t)
        case .cards: CatalogCardsPage(t: t)
        case .tabgrid: CatalogTabGridPage(t: t)
        case .chips: CatalogChipsPage(t: t)
        case .composer: CatalogComposerPage(t: t)
        case .transcript: CatalogTranscriptPage(t: t)
        case .terminal: CatalogTerminalPage(t: t)
        case .notices: CatalogNoticesPage(t: t)
        case .states: CatalogStatesPage(t: t)
        case .onboarding: CatalogOnboardingPage(t: t)
        case .inputs: CatalogInputsPage(t: t)
        case .sheets: CatalogSheetsPage(t: t, presentsAtOnce: group == "presented")
        case .switches: CatalogSwitchesPage(t: t)
        }
    }
}
#endif
