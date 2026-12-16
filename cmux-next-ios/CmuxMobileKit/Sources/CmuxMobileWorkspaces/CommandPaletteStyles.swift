#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import SwiftUI
import UIKit

private let theme = CmuxMobileTheme.standard

// The command palette's prototype styles (Developer > Switches > Command Palette Style, or the
// Style menu at the bottom of any palette in a DEBUG build). They share one model: the rows of
// `paletteRows(_:scope:)`, `pick` and `paletteDismissed`, so a row runs the same way in each.

/// How the palette is drawn. Release builds always draw today's sheet.
enum PaletteStyle: String, CaseIterable, Identifiable {
    /// Today's sheet (`CommandPaletteSheet`).
    case sheet
    /// A: a glass search field takes the top bar's place; the results drop down from it.
    case spotlight
    /// B: the field sits over the composer, the results stack upward, the best one nearest the thumb.
    case thumb
    /// C: a blurred screen of one-tap command tiles and recent tabs; a two-finger pull down opens it.
    case grid
    /// D: a medium-detent sheet of four big tiles and the tab's own actions, its search at the bottom.
    case detent

    var id: String { rawValue }
    static let key = DevSwitch.paletteStyle.key

    static func named(_ name: String) -> PaletteStyle {
        #if DEBUG
        PaletteStyle(rawValue: name) ?? .sheet
        #else
        .sheet
        #endif
    }

    var label: String { DevSwitch.paletteStyle.label(of: rawValue) }
    /// Drawn in a system sheet (`WorkspacePages`); the others are an overlay over the workspace.
    var usesSheet: Bool { self == .sheet || self == .detent }
}

/// The palette's recently run actions (not tabs or typed text), newest first.
enum PaletteRecents {
    static let key = "cmuxMobile.palette.recents"
    static let limit = 6

    static func note(_ id: String, _ defaults: UserDefaults = .standard) {
        guard id == "tab.search" || !(id.hasPrefix("tab.") || id.hasPrefix("text.")) else { return }
        var ids = self.ids(defaults).filter { $0 != id }
        ids.insert(id, at: 0)
        defaults.set(Array(ids.prefix(limit)), forKey: key)
    }

    static func ids(_ defaults: UserDefaults = .standard) -> [String] {
        defaults.stringArray(forKey: key) ?? []
    }
}

extension WorkspaceTabsSource {
    /// The rows for `query`: the matching actions, then what the typed text opens, then tabs (every
    /// tab in Search Tabs; matches only once something is typed in the full palette).
    func paletteRows(_ query: String, scope: PaletteScope) -> [PaletteCommand] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        let text = scope == .actions ? paletteText(query) : []
        let matched = paletteActionRows.filter { $0.matches(query) }
        let tabs = scope == .tabs || !trimmed.isEmpty
            ? paletteTabs(matching: trimmed, limit: scope == .tabs ? 200 : 30) : []
        return matched + text + tabs
    }

    /// The actions worth one tap: the recently run ones still offered for this tab, then the new-tab
    /// options, Search Tabs and the jumps, then the rest, `limit` in all.
    func paletteSuggestions(limit: Int) -> [PaletteCommand] {
        let rows = paletteActionRows.filter { $0.isEnabled && !$0.isDestructive }
        var out: [PaletteCommand] = []
        func add(_ row: PaletteCommand) { if !out.contains(where: { $0.id == row.id }) { out.append(row) } }
        for id in PaletteRecents.ids() { if let row = rows.first(where: { $0.id == id }) { add(row) } }
        rows.filter { $0.id.hasPrefix("new.") }.forEach(add)
        rows.filter { ["tab.search", "jumpToUnread", "jumpToLastPrompt"].contains($0.id) }.forEach(add)
        rows.forEach(add)
        return Array(out.prefix(limit))
    }

    /// Runs the first enabled row (Return in the field).
    func pickFirst(_ rows: [PaletteCommand]) {
        if let first = rows.first(where: \.isEnabled) { pick(first) }
    }
}

// MARK: - The overlay styles

/// The overlay styles over a workspace (A, B and C), and what opens them: the composer's ⌘
/// button under Thumb and a two-finger pull down under Grid. The sheet styles are `WorkspacePages`'.
struct PaletteStyleHost: ViewModifier {
    let source: WorkspaceTabsSource
    @AppStorage(PaletteStyle.key) private var styleName = DevSwitch.paletteStyle.defaultValue

    @ViewBuilder
    func body(content: Content) -> some View {
        #if DEBUG
        let style = PaletteStyle.named(styleName)
        content
            .overlay {
                ZStack {
                    if let scope = source.palette, !style.usesSheet {
                        overlay(style, scope)
                            // A picked row runs once the overlay is gone, as the sheet's does.
                            .onDisappear { source.paletteDismissed() }
                            .transition(.opacity)
                    }
                }
                .animation(.smooth(duration: 0.28).unlessReduceMotion, value: source.palette)
                .animation(.smooth(duration: 0.28).unlessReduceMotion, value: style)
            }
            .background {
                TwoFingerPullDown(enabled: style == .grid && source.palette == nil) { source.openPalette() }
            }
            .onChange(of: style, initial: true) { _, style in offerComposerButton(style) }
            .onAppear { offerComposerButton(style) }
            .onDisappear { CommandPaletteEntry.shared.withdraw(source) }
        #else
        // Release draws only today's sheet (`PaletteStyle.named` is `.sheet` there): no overlay, no
        // two-finger recognizer on the window, no ⌘ button in the composer.
        content
        #endif
    }

    @ViewBuilder private func overlay(_ style: PaletteStyle, _ scope: PaletteScope) -> some View {
        switch style {
        case .spotlight: SpotlightPalette(source: source, scope: scope)
        case .thumb: ThumbPalette(source: source, scope: scope)
        case .grid: GridPalette(source: source, scope: scope)
        case .sheet, .detent: EmptyView()
        }
    }

    private func offerComposerButton(_ style: PaletteStyle) {
        if style == .thumb {
            CommandPaletteEntry.shared.offer(source) { [weak source] in source?.openPalette() }
        } else {
            CommandPaletteEntry.shared.withdraw(source)
        }
    }
}

/// A: Spotlight drop. The field takes the top bar's place, the page blurs, and one glass panel
/// drops from the field: one-tap chips of recent and suggested actions, then every action; typing
/// filters actions, adds Open Link / New Tab from Text, and finds tabs in every workspace.
struct SpotlightPalette: View {
    let source: WorkspaceTabsSource
    let scope: PaletteScope
    @State private var query = ""
    @FocusState private var focused: Bool
    @State private var shown = false

    var body: some View {
        let rows = source.paletteRows(query, scope: scope)
        let typed = !query.trimmingCharacters(in: .whitespaces).isEmpty
        ZStack(alignment: .top) {
            PaletteScrim(blur: true) { source.palette = nil }
            VStack(spacing: 10) {
                HStack(spacing: 10) {
                    PaletteField(query: $query, focus: $focused, scope: scope) { source.pickFirst(rows) } close: { source.palette = nil }
                        .glassEffect(.regular.interactive(), in: .capsule)
                    Button(String(localized: "Cancel", bundle: .module)) { source.palette = nil }
                        .font(.body.weight(.medium))
                        .foregroundStyle(theme.colors.label.color)
                        .buttonStyle(.cmuxPressFill)
                        .accessibilityIdentifier("palette.close")
                }
                .padding(.horizontal, 12)
                PaletteResultsList(rows: rows, query: query, scope: scope,
                                   top: !typed && scope == .actions
                                       ? AnyView(PaletteChips(commands: source.paletteSuggestions(limit: 4)) { source.pick($0) }.padding(.bottom, 6))
                                       : nil,
                                   bottom: AnyView(PaletteStylePicker().padding(.vertical, 8))) { source.pick($0) }
                .glassEffect(.regular, in: .rect(cornerRadius: 28))
                .padding(.horizontal, 10)
                .offset(y: shown ? 0 : -18)
                .scaleEffect(shown ? 1 : 0.97, anchor: .top)
                .opacity(shown ? 1 : 0)
            }
            .padding(.top, 6)
            .padding(.bottom, 8)
        }
        .onAppear {
            focused = true
            withAnimation(.spring(duration: 0.38, bounce: 0.18).unlessReduceMotion) { shown = true }
        }
        // A container of its own: an identifier on a plain stack would replace every child's.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("palette")
    }
}

/// B: Thumb palette. The field sits where the composer is, a ⌘ Run pill at its start; the results
/// stack upward from it with the best match nearest the thumb, and Return runs it.
struct ThumbPalette: View {
    let source: WorkspaceTabsSource
    let scope: PaletteScope
    @State private var query = ""
    @FocusState private var focused: Bool
    @State private var shown = false

    var body: some View {
        let typed = !query.trimmingCharacters(in: .whitespaces).isEmpty
        let rows = typed || scope == .tabs ? source.paletteRows(query, scope: scope) : source.paletteSuggestions(limit: 6)
        ZStack(alignment: .bottom) {
            PaletteScrim(blur: false) { source.palette = nil }
            VStack(spacing: 8) {
                PaletteResultsList(rows: rows, query: query, scope: scope, reversed: true,
                                   actionsTitle: typed ? nil : "Suggested",
                                   top: AnyView(PaletteStylePicker().padding(.vertical, 8))) { source.pick($0) }
                    .frame(maxHeight: PaletteResultsList.height(rows, scope: scope, max: 420) + 48)
                    .glassEffect(.regular, in: .rect(cornerRadius: 26))
                    .offset(y: shown ? 0 : 24)
                    .opacity(shown ? 1 : 0)
                HStack(spacing: 8) {
                    Button { source.palette = nil } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(theme.colors.label.color)
                            .frame(width: 46, height: 46)
                    }
                    .buttonStyle(.cmuxPressGlass)
                    .glassEffect(.regular.interactive(), in: .circle)
                    .paletteOpaqueUnderlay(in: .circle)
                    .accessibilityLabel(Text("Close", bundle: .module))
                    .accessibilityIdentifier("palette.close")
                    HStack(spacing: 6) {
                        // The page's own colors inverted: the app's accent is white in dark mode,
                        // which left white text on a white pill.
                        Label(String(localized: "Run", bundle: .module), systemImage: "command")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(theme.colors.bg.color)
                            .padding(.horizontal, 10)
                            .frame(height: 30)
                            .background(Capsule().fill(theme.colors.label.color))
                            .padding(.leading, 8)
                        PaletteField(query: $query, focus: $focused, scope: scope, icon: false) {
                            source.pickFirst(rows)
                        } close: { source.palette = nil }
                    }
                    .glassEffect(.regular.interactive(), in: .capsule)
                    // Drawn over the agent composer: through bare glass its placeholder and its
                    // send/stop button read behind the typed text and the clear button.
                    .paletteOpaqueUnderlay(in: .capsule)
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 8)
        }
        .onAppear {
            focused = true
            withAnimation(.spring(duration: 0.36, bounce: 0.2).unlessReduceMotion) { shown = true }
        }
        // A container of its own: an identifier on a plain stack would replace every child's.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("palette")
    }
}

/// C: Command grid. A blurred screen, as Spotlight's: eight one-tap command tiles, then this
/// team's tabs; the field at the top searches everything. The keyboard waits for a tap on the field,
/// so the tiles are in reach first.
struct GridPalette: View {
    let source: WorkspaceTabsSource
    let scope: PaletteScope
    @State private var query = ""
    @FocusState private var focused: Bool
    @State private var shown = false

    var body: some View {
        let typed = !query.trimmingCharacters(in: .whitespaces).isEmpty
        ZStack(alignment: .top) {
            Rectangle().fill(.regularMaterial).ignoresSafeArea()
                .onTapGesture { source.palette = nil }
            VStack(spacing: 14) {
                HStack(spacing: 10) {
                    PaletteField(query: $query, focus: $focused, scope: scope) {
                        source.pickFirst(source.paletteRows(query, scope: scope))
                    } close: { source.palette = nil }
                        .glassEffect(.regular.interactive(), in: .capsule)
                    Button(String(localized: "Cancel", bundle: .module)) { source.palette = nil }
                        .font(.body.weight(.medium))
                        .foregroundStyle(theme.colors.label.color)
                        .buttonStyle(.cmuxPressFill)
                        .accessibilityIdentifier("palette.close")
                }
                .padding(.horizontal, 14)
                if typed || scope == .tabs {
                    PaletteResultsList(rows: source.paletteRows(query, scope: scope), query: query, scope: scope) { source.pick($0) }
                        .glassEffect(.regular, in: .rect(cornerRadius: 26))
                        .padding(.horizontal, 10)
                } else {
                    // Top-aligned cells: every square on one line and every name starting under it, whether
                    // the name takes one line or two (centered cells dropped a one-line tile's square).
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 74, maximum: 96), spacing: 6, alignment: .top)],
                              alignment: .center, spacing: 16) {
                        ForEach(source.paletteSuggestions(limit: 8)) { command in
                            PaletteTile(command: command) { source.pick(command) }
                        }
                    }
                    .padding(.horizontal, 14)
                    .scaleEffect(shown ? 1 : 0.92)
                    .opacity(shown ? 1 : 0)
                    Text("Tabs", bundle: .module)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(theme.colors.label2.color)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 24)
                        .padding(.bottom, -8)
                    PaletteResultsList(rows: source.paletteTabs(matching: "", limit: 30), query: "", scope: .tabs, showsHeaders: false) {
                        source.pick($0)
                    }
                    .glassEffect(.regular, in: .rect(cornerRadius: 26))
                    .padding(.horizontal, 10)
                }
                PaletteStylePicker()
            }
            .padding(.top, 6)
            .padding(.bottom, 8)
        }
        .onAppear {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            withAnimation(.spring(duration: 0.4, bounce: 0.25).unlessReduceMotion) { shown = true }
        }
        // A container of its own: an identifier on a plain stack would replace every child's.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("palette")
    }
}

// MARK: - D: the detent sheet

/// D: a medium-detent glass sheet: four big tiles, then the tab's own actions; the search field
/// sits at the bottom (iOS 26's place for it) and focusing it grows the sheet to large.
struct DetentPaletteSheet: View {
    let source: WorkspaceTabsSource
    let scope: PaletteScope
    @State private var query = ""
    @FocusState private var focused: Bool
    @State private var detent: PresentationDetent = .medium

    var body: some View {
        let typed = !query.trimmingCharacters(in: .whitespaces).isEmpty
        let tiles = source.paletteSuggestions(limit: 4)
        // The results over a field bar of their own, in one stable stack: the field kept in a
        // safe-area inset of the switching results was rebuilt at the first typed letter, which
        // took its focus (PaletteStylesUITests: "n", then no keyboard), and rows showed through it.
        ZStack {
                if typed || scope == .tabs {
                    PaletteResultsList(rows: source.paletteRows(query, scope: scope), query: query, scope: scope,
                                       bottom: AnyView(EmptyView())) { source.pick($0) }
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150, maximum: 240), spacing: 8)], spacing: 8) {
                                ForEach(tiles) { command in
                                    PaletteBigTile(command: command) { source.pick(command) }
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.top, 6)
                            let rest = source.paletteActionRows.filter { row in !tiles.contains { $0.id == row.id } }
                            PaletteRowsStack(rows: rest, query: "", scope: scope, actionsTitle: String(localized: "This tab", bundle: .module)) { source.pick($0) }
                                .padding(.horizontal, 6)
                        }
                    }
                    .accessibilityIdentifier("palette.results")
                    // The field bar below is this list's bottom edge.
                    .paletteScrollEdges(bottom: AnyView(EmptyView()))
                }
        }
        .frame(maxHeight: .infinity)
        // The field bar over the lists' bottom edge (a bar of the one stable stack, so it keeps
        // its focus as the lists switch), with the system's scroll edge effect under it.
        .safeAreaBar(edge: .bottom, spacing: 0) {
            VStack(spacing: 8) {
                PaletteField(query: $query, focus: $focused, scope: scope) {
                    source.pickFirst(source.paletteRows(query, scope: scope))
                } close: { source.palette = nil }
                    .glassEffect(.regular.interactive(), in: .capsule)
                    // Rows scroll under this bar: through bare glass they read behind the field's text.
                    .paletteOpaqueUnderlay(in: .capsule)
                PaletteStylePicker()
            }
            .padding(.horizontal, 14)
            .padding(.top, 8)
            .padding(.bottom, 6)
        }
        .scrollEdgeEffectStyle(.soft, for: .bottom)
        .presentationDetents([.medium, .large], selection: $detent)
        .presentationDragIndicator(.visible)
        // Focusing the field grows the sheet to large; typing never moves it again.
        .onChange(of: focused) { _, focused in if focused, detent != .large { withAnimation { detent = .large } } }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("palette")
    }
}

// MARK: - Shared parts

/// The page behind an overlay style: dimmed (and blurred for Spotlight); a tap closes the palette.
private struct PaletteScrim: View {
    var blur: Bool
    let close: () -> Void

    var body: some View {
        ZStack {
            if blur { Rectangle().fill(.ultraThinMaterial) }
            Color.black.opacity(blur ? 0.18 : 0.32)
        }
        .ignoresSafeArea()
        .contentShape(.rect)
        .onTapGesture(perform: close)
        .accessibilityLabel(String(localized: "Close palette", bundle: .module))
        .accessibilityAddTraits(.isButton)
    }
}

/// The search field: focused as the palette opens (except Grid's); Return runs the first row,
/// Escape on a hardware keyboard closes the palette.
private struct PaletteField: View {
    @Binding var query: String
    var focus: FocusState<Bool>.Binding
    let scope: PaletteScope
    var icon = true
    let submit: () -> Void
    let close: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            if icon {
                Image(systemName: "magnifyingglass").foregroundStyle(theme.colors.label2.color)
            }
            TextField(scope == .tabs ? String(localized: "Search tabs", bundle: .module) : String(localized: "Search actions, tabs, or a link", bundle: .module), text: $query)
                .focused(focus)
                .submitLabel(.go)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .onSubmit(submit)
                .onKeyPress(.escape) { close(); return .handled }
                .accessibilityIdentifier("palette.field")
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                }
                .buttonStyle(.cmuxPressFillCircle)
                .accessibilityLabel(Text("Clear", bundle: .module))
            }
        }
        .font(.body)
        .padding(.horizontal, 14)
        .frame(height: 48)
    }
}

/// The results in sections (Actions, what the text opens, tabs), scrolling; `reversed` puts the
/// sections and rows bottom-up so the best match is the last row, nearest the field under it.
struct PaletteResultsList: View {
    let rows: [PaletteCommand]
    let query: String
    let scope: PaletteScope
    var reversed = false
    var actionsTitle: String? = nil
    var showsHeaders = true
    /// What sits over the list's top and bottom edges inside its card (chips, the Style menu):
    /// safe-area bars, so rows scrolled under them get the system's scroll edge effect. Nil: a
    /// thin band that does the same at the card's own edge.
    var top: AnyView? = nil
    var bottom: AnyView? = nil
    let pick: (PaletteCommand) -> Void

    var body: some View {
        let typed = !query.trimmingCharacters(in: .whitespaces).isEmpty
        if rows.isEmpty {
            VStack(spacing: 0) {
                top
                Group {
                    if typed { ContentUnavailableView.search(text: query) }
                    else { ContentUnavailableView(String(localized: "No tabs", bundle: .module), systemImage: "square.on.square") }
                }
                .frame(maxWidth: .infinity, minHeight: 180)
                bottom
            }
        } else {
            ScrollView {
                PaletteRowsStack(rows: rows, query: query, scope: scope, reversed: reversed, actionsTitle: actionsTitle,
                                 showsHeaders: showsHeaders, pick: pick)
                    .padding(.horizontal, 6)
            }
            .defaultScrollAnchor(reversed ? .bottom : .top)
            // Each query gets a fresh list that rests at its edge, where the best match (the row
            // Return runs) is. A list scrolled before typing kept its offset, so that row was off
            // screen (Spotlight and Thumb). Scrolling the old list to its edge on the query change
            // instead left Thumb's shrunken no-results list scrolled past its two rows: an empty card.
            .id(query)
            .scrollDismissesKeyboard(.never)
            .scrollBounceBehavior(.basedOnSize)
            // On the scroll view itself, before its bars: set after them it also named the
            // chips' own scroll view, so a swipe meant for the list landed on a chip and ran it.
            .accessibilityIdentifier("palette.results")
            .paletteScrollEdges(top: top, bottom: bottom)
        }
    }

    /// About how tall `rows` draw (header and row heights), capped at `max`: a list that hugs its rows.
    static func height(_ rows: [PaletteCommand], scope: PaletteScope, max: CGFloat) -> CGFloat {
        guard !rows.isEmpty else { return 180 }
        let sections = Set(rows.map(\.section)).count
        let body = rows.reduce(CGFloat(0)) { $0 + ($1.subtitle?.isEmpty == false ? 58 : 50) }
        return min(max, body + CGFloat(sections) * 34 + 12)
    }
}

/// An edge band (`safeAreaBar`): empty and untouchable, it only tells the scroll view where its
/// edge effect goes, here the card's own rounded edge.
private struct PaletteEdgeBand: View {
    /// Tall enough for the soft effect to read as a fade: at 8 pt a row under the card's edge
    /// looked cut off.
    var height: CGFloat = 16
    var body: some View {
        Color.clear.frame(height: height).allowsHitTesting(false).accessibilityHidden(true)
    }
}

extension View {
    /// The default sheet's Style menu, in a bar rather than an inset: rows scrolled under it get the
    /// system's scroll edge effect, as they do under the search bar at the top. DEBUG builds only
    /// (where `PaletteStyle.named` reads the switch); a Release build adds no bar and no edge style,
    /// so its palette sheet is exactly today's.
    @ViewBuilder
    func paletteStyleMenuBar() -> some View {
        #if DEBUG
        safeAreaBar(edge: .bottom) { PaletteStylePicker().padding(.bottom, 4) }
            .scrollEdgeEffectStyle(.soft, for: .vertical)
        #else
        self
        #endif
    }

    /// An opaque fill in the page's color behind a glass control that sits over other content (the
    /// composer, scrolled rows), so that content never reads through it; the glass still draws on top.
    func paletteOpaqueUnderlay<S: Shape>(in shape: S) -> some View {
        background(theme.colors.bg.color, in: shape)
    }

    /// Every palette list scrolls under its edges with the system's soft scroll edge effect: the
    /// card's own bars (`top`, `bottom`) or a thin band where it has none. The effect shows only
    /// while rows are under an edge; a list at rest at that edge shows none.
    func paletteScrollEdges(top: AnyView? = nil, bottom: AnyView? = nil) -> some View {
        safeAreaBar(edge: .top, spacing: 0) { top ?? AnyView(PaletteEdgeBand()) }
            .safeAreaBar(edge: .bottom, spacing: 0) { bottom ?? AnyView(PaletteEdgeBand()) }
            .scrollEdgeEffectStyle(.soft, for: .vertical)
    }
}

/// One section's rows, in the order they draw.
struct PaletteGroup: Identifiable {
    let section: PaletteCommand.Section
    var rows: [PaletteCommand]
    var id: Int { section.rawValue }
}

/// The rows in their sections, not scrolling (a list's content, or a sheet's lower half).
struct PaletteRowsStack: View {
    let rows: [PaletteCommand]
    let query: String
    let scope: PaletteScope
    var reversed = false
    var actionsTitle: String? = nil
    var showsHeaders = true
    let pick: (PaletteCommand) -> Void

    var body: some View {
        let typed = !query.trimmingCharacters(in: .whitespaces).isEmpty
        let top = typed ? rows.first(where: \.isEnabled)?.id : nil
        var groups: [PaletteGroup] = []
        for row in rows {
            if let last = groups.indices.last, groups[last].section == row.section { groups[last].rows.append(row) }
            else { groups.append(PaletteGroup(section: row.section, rows: [row])) }
        }
        if reversed { groups = groups.reversed().map { PaletteGroup(section: $0.section, rows: $0.rows.reversed()) } }
        return LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(groups) { group in
                if showsHeaders {
                    Text(title(group.section))
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(theme.colors.label2.color)
                        .padding(.horizontal, 14)
                        .padding(.top, 12)
                        .padding(.bottom, 4)
                }
                ForEach(group.rows) { command in
                    PaletteResultRow(command: command, isTop: command.id == top) { pick(command) }
                }
            }
        }
    }

    private func title(_ section: PaletteCommand.Section) -> String {
        switch section {
        case .actions: actionsTitle ?? String(localized: "Actions", bundle: .module)
        case .text: WorkspaceTabsSource.newTabFromTextTitle
        case .tabs: scope == .tabs ? String(localized: "Tabs", bundle: .module) : String(localized: "Tabs in all workspaces", bundle: .module)
        }
    }
}

/// One result: symbol, title and where it is; the row Return runs is filled and shows ↩.
private struct PaletteResultRow: View {
    let command: PaletteCommand
    var isTop = false
    let pick: () -> Void

    var body: some View {
        Button(action: pick) {
            HStack(spacing: 14) {
                Image(symbol: command.systemImage)
                    .font(.system(size: 17))
                    .frame(width: 26)
                    .foregroundStyle(command.isDestructive ? Color.red : theme.colors.label2.color)
                VStack(alignment: .leading, spacing: 2) {
                    Text(command.title)
                        .foregroundStyle(command.isDestructive ? Color.red : theme.colors.label.color)
                        .lineLimit(1)
                    if let subtitle = command.subtitle, !subtitle.isEmpty {
                        Text(subtitle).font(.footnote).foregroundStyle(theme.colors.label2.color).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                if isTop {
                    Image(systemName: "return")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(theme.colors.label2.color)
                }
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 50)
            .background {
                if isTop { RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.primary.opacity(0.08)) }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.cmuxPressFill)
        .disabled(!command.isEnabled)
        .opacity(command.isEnabled ? 1 : 0.4)
        .accessibilityIdentifier("palette.row.\(command.id)")
    }
}

/// A: the one-tap chips over Spotlight's list.
private struct PaletteChips: View {
    let commands: [PaletteCommand]
    let pick: (PaletteCommand) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(commands) { command in // visible-only: at most 4 chips (paletteSuggestions(limit: 4))
                    Button { pick(command) } label: {
                        Label(command.title.replacingOccurrences(of: "…", with: ""), systemImage: command.systemImage)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(theme.colors.label.color)
                            .padding(.horizontal, 12)
                            .frame(height: 36)
                    }
                    .buttonStyle(.cmuxPressGlass)
                    .glassEffect(.regular.interactive(), in: .capsule)
                    .accessibilityIdentifier("palette.chip.\(command.id)")
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 12)
            .padding(.bottom, 2)
        }
    }
}

/// C: a command as an app-icon-sized glass tile with its name under it.
private struct PaletteTile: View {
    let command: PaletteCommand
    let pick: () -> Void

    var body: some View {
        Button(action: pick) {
            VStack(spacing: 6) {
                Image(symbol: command.systemImage)
                    .font(.system(size: 24))
                    .foregroundStyle(theme.colors.label.color)
                    .frame(width: 62, height: 62)
                    .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 18, style: .continuous))
                Text(command.title.replacingOccurrences(of: "…", with: ""))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(theme.colors.label.color)
                    .multilineTextAlignment(.center)
                    // Two lines kept for every name, so each tile is the same height.
                    .lineLimit(2, reservesSpace: true)
                    .frame(maxWidth: .infinity, alignment: .top)
            }
            .frame(maxWidth: .infinity, alignment: .top)
        }
        .buttonStyle(.cmuxPressGlass)
        .accessibilityIdentifier("palette.tile.\(command.id)")
    }
}

/// D: a wide tile with the command's symbol over its name.
private struct PaletteBigTile: View {
    let command: PaletteCommand
    let pick: () -> Void

    var body: some View {
        Button(action: pick) {
            VStack(alignment: .leading, spacing: 14) {
                Image(symbol: command.systemImage).font(.system(size: 20))
                Text(command.title.replacingOccurrences(of: "…", with: ""))
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
            .foregroundStyle(theme.colors.label.color)
            .frame(maxWidth: .infinity, minHeight: 84, alignment: .topLeading)
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(Color.primary.opacity(0.08)))
            .contentShape(.rect)
        }
        .buttonStyle(.cmuxPressFill)
        .accessibilityIdentifier("palette.tile.\(command.id)")
    }
}

/// DEBUG builds: the style menu at the bottom of every palette, to compare the styles by hand.
/// Switching redraws the open palette in the new style at once.
struct PaletteStylePicker: View {
    @AppStorage(PaletteStyle.key) private var style = DevSwitch.paletteStyle.defaultValue

    var body: some View {
        #if DEBUG
        Menu {
            Picker(String(localized: "Command Palette Style", bundle: .module), selection: $style) {
                ForEach(PaletteStyle.allCases) { Text($0.label).tag($0.rawValue) }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "paintpalette")
                Text(PaletteStyle.named(style).label)
                Image(systemName: "chevron.up.chevron.down").font(.caption2.weight(.bold))
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(theme.colors.label2.color)
            .padding(.horizontal, 12)
            .frame(height: 32)
            .glassEffect(.regular.interactive(), in: .capsule)
        }
        .accessibilityIdentifier("palette.style")
        #else
        EmptyView()
        #endif
    }
}

// MARK: - C's two-finger pull down

/// Grid's way in: two fingers pulled down anywhere on the workspace (as Spotlight's swipe down on
/// the Home Screen). The recognizer sits on the window beside the page's own gestures, never
/// cancelling their touches; a pinch (the two fingers spreading or closing) is left to the zoom.
struct TwoFingerPullDown: UIViewRepresentable {
    let enabled: Bool
    let action: @MainActor () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> Probe {
        let view = Probe()
        view.recognizer = context.coordinator.recognizer
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: Probe, context: Context) {
        context.coordinator.action = action
        context.coordinator.recognizer.isEnabled = enabled
    }

    static func dismantleUIView(_ view: Probe, coordinator: Coordinator) {
        coordinator.recognizer.view?.removeGestureRecognizer(coordinator.recognizer)
    }

    /// Puts the recognizer on its window while it is in one.
    final class Probe: UIView {
        weak var recognizer: UIPanGestureRecognizer?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard let recognizer else { return }
            if let window { window.addGestureRecognizer(recognizer) } else { recognizer.view?.removeGestureRecognizer(recognizer) }
        }
    }

    @MainActor final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        let recognizer = UIPanGestureRecognizer()
        var action: (@MainActor () -> Void)?
        private var fired = false
        private var startSpread: CGFloat = 0

        override init() {
            super.init()
            recognizer.minimumNumberOfTouches = 2
            recognizer.maximumNumberOfTouches = 2
            recognizer.cancelsTouchesInView = false
            recognizer.delaysTouchesBegan = false
            recognizer.delaysTouchesEnded = false
            recognizer.delegate = self
            recognizer.addTarget(self, action: #selector(pan(_:)))
        }

        @objc private func pan(_ recognizer: UIPanGestureRecognizer) {
            switch recognizer.state {
            case .began:
                fired = false
                startSpread = spread(recognizer)
            case .changed:
                guard !fired, recognizer.numberOfTouches == 2 else { return }
                if abs(spread(recognizer) - startSpread) > 60 { return }
                let t = recognizer.translation(in: recognizer.view)
                if t.y > 80, abs(t.x) < t.y * 0.6 {
                    fired = true
                    action?()
                }
            default:
                break
            }
        }

        private func spread(_ recognizer: UIPanGestureRecognizer) -> CGFloat {
            guard recognizer.numberOfTouches >= 2, let view = recognizer.view else { return 0 }
            let a = recognizer.location(ofTouch: 0, in: view), b = recognizer.location(ofTouch: 1, in: view)
            return hypot(a.x - b.x, a.y - b.y)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }
}
#endif
