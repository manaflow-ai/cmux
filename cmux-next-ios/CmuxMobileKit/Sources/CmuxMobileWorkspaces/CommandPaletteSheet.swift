#if os(iOS)
import CmuxMobileDesign
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// The command palette as a sheet over the workspace (HIG Sheets, Search fields): a search
/// field that has focus at once, then the rows that match. Return runs the first row; a picked
/// row runs once the sheet is gone (`WorkspaceTabsSource.paletteDismissed`).
struct CommandPaletteSheet: View {
    let source: WorkspaceTabsSource
    let scope: PaletteScope
    @State private var query = ""
    @FocusState private var searching: Bool

    var body: some View {
        let rows = visibleRows
        NavigationStack {
            List {
                section(PaletteCommand.Section.actions, String(localized: "Actions", bundle: .module), rows)
                section(.text, WorkspaceTabsSource.newTabFromTextTitle, rows)
                section(.tabs, scope == .tabs ? String(localized: "Tabs", bundle: .module) : String(localized: "Tabs in all workspaces", bundle: .module), rows)
            }
            .listStyle(.insetGrouped)
            .overlay {
                if rows.isEmpty {
                    if query.isEmpty {
                        if scope == .tabs {
                            ContentUnavailableView(String(localized: "No tabs", bundle: .module), systemImage: "square.on.square",
                                                   description: Text("This team's Macs list no tabs.", bundle: .module))
                        }
                    } else {
                        ContentUnavailableView.search(text: query)
                    }
                }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: scope == .tabs ? String(localized: "Search tabs", bundle: .module) : String(localized: "Search actions, tabs, or type a link", bundle: .module))
            .searchFocused($searching)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .onSubmit(of: .search) {
                if let first = rows.first(where: \.isEnabled) { source.pick(first) }
            }
            .navigationTitle(scope == .tabs ? String(localized: "mobile.workspaces.searchTabs.title", defaultValue: "Search Tabs", bundle: .module) : String(localized: "Command Palette", bundle: .module))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Close", bundle: .module), systemImage: "xmark") { source.palette = nil }
                        .accessibilityIdentifier("palette.close")
                }
            }
        }
        // DEBUG only: the Style menu that tries the prototype palettes. Release keeps today's sheet.
        .paletteStyleMenuBar()
        // Search is the sheet's purpose (HIG Search fields): the field takes focus once the
        // sheet is up. Set from onAppear alone it was sometimes dropped (rig run).
        .task { searching = true }
        .accessibilityIdentifier("palette")
    }

    /// The matching actions, then what the typed text opens, then tabs (every tab in Search
    /// Tabs; matches only once something is typed in the full palette). Return runs the first.
    private var visibleRows: [PaletteCommand] { source.paletteRows(query, scope: scope) }

    @ViewBuilder
    private func section(_ kind: PaletteCommand.Section, _ title: String, _ rows: [PaletteCommand]) -> some View {
        let shown = rows.filter { $0.section == kind }
        if !shown.isEmpty {
            Section(title) {
                ForEach(shown) { command in
                    PaletteRow(command: command) { source.pick(command) }
                }
            }
        }
    }
}

/// One row: its symbol, title and where it is.
private struct PaletteRow: View {
    let command: PaletteCommand
    let pick: @MainActor () -> Void

    var body: some View {
        Button(action: pick) {
            HStack(spacing: 14) {
                Image(symbol: command.systemImage)
                    .frame(width: 24)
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
            }
            .contentShape(.rect)
        }
        .buttonStyle(.cmuxPressFill)
        .disabled(!command.isEnabled)
        .accessibilityIdentifier("palette.row.\(command.id)")
    }
}

/// Cmd-Shift-P (the Mac's Command Palette…) and Cmd-K open the palette from a hardware
/// keyboard. Cmd-K is left to a terminal on screen, where it is Ghostty's Clear Screen.
/// Zero-size, transparent buttons, so the keys are listed in the keyboard's shortcut overlay
/// and never take a touch or a VoiceOver stop.
struct PaletteKeys: View {
    let source: WorkspaceTabsSource

    var body: some View {
        let terminalShown = source.tabs.first { $0.id == source.activeTabID }?.kind == .terminal
        ZStack {
            Button(String(localized: "Command Palette", bundle: .module)) { source.openPalette() }
                .keyboardShortcut("p", modifiers: [.command, .shift])
            if !terminalShown {
                Button(String(localized: "Search actions and tabs", bundle: .module)) { source.openPalette() }
                    .keyboardShortcut("k", modifiers: .command)
            }
        }
        .frame(width: 0, height: 0)
        .opacity(0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
#endif
