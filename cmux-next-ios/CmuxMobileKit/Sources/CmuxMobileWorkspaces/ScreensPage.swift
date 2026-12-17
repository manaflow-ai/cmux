#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import CmuxSpinner
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// Screens: the workspace's screens on the Mac (its screen bar, `ScreenActionCatalog`), pushed
/// from the page menu (swipe back returns). One section per screen with its tabs; the current
/// screen (where this phone's new tabs open) is marked. A screen's menu selects, renames or
/// closes it; + makes a new one. Everything is what the Mac lists.
struct ScreensPage: View {
    let source: WorkspaceTabsSource
    @State private var screenName = ""

    var body: some View {
        content
            .navigationTitle(String(localized: "Screens", bundle: .module))
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarOwned(.visible)
            .toolbar {
                if source.canEditTabs {
                    ToolbarItem(placement: .primaryAction) {
                        Button(String(localized: "New Screen", bundle: .module), systemImage: "plus") { Task { await source.newScreen() } }
                            .disabled(source.pendingTabTitle != nil)
                            .accessibilityIdentifier("screens.new")
                    }
                }
            }
            .background(theme.colors.bg.color.ignoresSafeArea())
            .overlay(alignment: .bottom) { PageToast(source: source) }
            .alert(String(localized: "mobile.workspaces.renameScreen.title", defaultValue: "Rename Screen", bundle: .module), isPresented: Binding(
                get: { source.renamingScreen != nil },
                set: { shown in if !shown { source.renamingScreen = nil } }
            ), presenting: source.renamingScreen) { screen in
                TextField(source.screenTitle(screen), text: $screenName)
                    // Names are code-like: no autocorrect, no capitals (full verify D5).
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .accessibilityIdentifier("screens.rename.field")
                Button(String(localized: "Cancel", bundle: .module), role: .cancel) {}
                Button(String(localized: "Rename", bundle: .module)) { Task { await source.renameScreen(screen, to: screenName) } }
                    .keyboardShortcut(.defaultAction)
            }
            // Close Screen's question when a tab on it is busy (the workspace's own is under this page).
            .alert(source.pendingClose?.title ?? "", isPresented: Binding(
                get: { source.pendingClose != nil },
                set: { shown in if !shown { source.resolvePendingClose(false) } }
            )) {
                Button(String(localized: "Close", bundle: .module), role: .destructive) { source.resolvePendingClose(true) }
                Button(String(localized: "Cancel", bundle: .module), role: .cancel) { source.resolvePendingClose(false) }
            } message: {
                Text(source.pendingClose?.message ?? "")
            }
            .accessibilityIdentifier("screens.page")
    }

    @ViewBuilder private var content: some View {
        if let screens = source.workspace?.screens, !screens.isEmpty {
            List {
                ForEach(Array(screens.enumerated()), id: \.element.id) { index, screen in
                    Section {
                        let tabs = source.tabs(on: screen)
                        if tabs.isEmpty {
                            Text("No tabs the \(CmuxMobileDevice.name) shows", bundle: .module).foregroundStyle(theme.colors.label2.color)
                        }
                        ForEach(tabs) { tab in row(tab) }
                    } header: {
                        header(screen, index: index, count: screens.count)
                    }
                }
                Section {} footer: {
                    Text("New tabs from this \(CmuxMobileDevice.name) open on the current screen.", bundle: .module)
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
        } else if source.awaitsMacList {
            // The Mac's list is on its way: loading, never "No Screens Yet".
            CmuxSpinner(label: Text("Loading screens from \(source.macName)…", bundle: .module))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityIdentifier("screens.loading")
        } else {
            ContentUnavailableView(String(localized: "No Screens Yet", bundle: .module), systemImage: "rectangle.stack",
                                   description: Text("\(source.macName) hasn't listed this workspace's screens.", bundle: .module))
        }
    }

    private func header(_ screen: MacScreen, index: Int, count: Int) -> some View {
        HStack(spacing: 6) {
            Text(screen.title(at: index)).textCase(nil)
            if screen.isActive {
                Text("Current", bundle: .module)
                    .textCase(nil)
                    .font(theme.type.meta.weight(.semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(theme.colors.label.color.opacity(0.08), in: .capsule)
            }
            Spacer()
            if source.canEditTabs {
                Menu {
                    if !screen.isActive {
                        Button(String(localized: "Select Screen", bundle: .module), systemImage: "checkmark.rectangle.stack") { Task { await source.selectScreen(screen) } }
                    }
                    Button(String(localized: "Duplicate Screen", bundle: .module), systemImage: "plus.square.on.square") { Task { await source.duplicateScreen(screen) } }
                    Button(String(localized: "Rename Screen…", bundle: .module), systemImage: "pencil") {
                        // The current name, so Rename without typing keeps it.
                        screenName = screen.name
                        source.renamingScreen = screen
                    }
                    if count > 1 {
                        Section {
                            Button(String(localized: "Close Screen", bundle: .module), systemImage: "xmark.rectangle", role: .destructive) {
                                Task { await source.closeScreen(screen) }
                            }
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.body)
                        .frame(minWidth: 44, minHeight: 32)
                        .contentShape(.rect)
                }
                .accessibilityLabel(Text("mobile.workspaces.ax.actions \(screen.title(at: index))", bundle: .module))
                .accessibilityIdentifier("screens.menu.\(screen.id)")
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func row(_ tab: WorkspaceTab) -> some View {
        Button {
            source.activate(tab.id)
            source.route = nil
            source.openedTab = tab.id
        } label: {
            Label {
                Text(tab.title).foregroundStyle(theme.colors.label.color).lineLimit(1)
            } icon: {
                Image(symbol: tab.systemImage).foregroundStyle(theme.colors.label2.color)
            }
        }
        .accessibilityIdentifier("screens.tab.\(tab.id)")
        .accessibilityHint(String(localized: "Opens the tab", bundle: .module))
    }
}
#endif
