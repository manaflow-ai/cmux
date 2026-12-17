#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import CmuxSpinner
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// Set Icon…: every SF Symbol this iPhone draws (the Mac's icon picker has every symbol its Mac
/// draws), searchable by name and keyword, or one emoji. A tap sets the icon on the Mac
/// (`set-workspace-metadata {icon}`) and closes the picker.
struct WorkspaceIconPicker: View {
    let workspace: Workspace
    let choose: (String?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var catalog: WorkspaceSymbolCatalog?
    @State private var query = ""
    @State private var emoji = ""

    var body: some View {
        NavigationStack {
            content
                .navigationTitle(String(localized: "Set Icon", bundle: .module))
                .navigationBarTitleDisplayMode(.inline)
                .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: String(localized: "Search symbols", bundle: .module))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(String(localized: "Cancel", bundle: .module)) { dismiss() }
                    }
                    if workspace.icon != nil {
                        ToolbarItem(placement: .destructiveAction) {
                            Button(String(localized: "Remove Icon", bundle: .module), role: .destructive) { pick(nil) }
                                .accessibilityIdentifier("iconPicker.remove")
                        }
                    }
                }
        }
        .task {
            guard catalog == nil else { return }
            catalog = await WorkspaceSymbolCatalog.load()
        }
        .accessibilityIdentifier("iconPicker")
    }

    @ViewBuilder private var content: some View {
        if let catalog {
            let names = catalog.search(query)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if query.isEmpty { emojiRow }
                    if catalog.names.isEmpty {
                        ContentUnavailableView(String(localized: "No Symbols", bundle: .module), systemImage: "questionmark.square.dashed",
                                               description: Text("This \(CmuxMobileDevice.name) didn't list its symbols. Type an emoji above.", bundle: .module))
                    } else if names.isEmpty {
                        ContentUnavailableView.search(text: query)
                    } else {
                        Text(String(localized: "mobile.workspaces.symbolCount", defaultValue: "\(names.count) symbols", bundle: .module))
                            .font(theme.type.meta)
                            .foregroundStyle(theme.colors.label2.color)
                            .padding(.horizontal, 20)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 52), spacing: 8)], spacing: 8) {
                            ForEach(names, id: \.self) { name in cell(name) }
                        }
                        .padding(.horizontal, 16)
                    }
                }
                .padding(.vertical, 12)
            }
            .background(theme.colors.bg.color.ignoresSafeArea())
        } else {
            CmuxSpinner(role: .page)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(theme.colors.bg.color.ignoresSafeArea())
        }
    }

    /// One emoji instead of a symbol, as the Mac's Emoji tab.
    private var emojiRow: some View {
        HStack(spacing: 12) {
            TextField(String(localized: "mobile.workspaces.iconEmoji.placeholder", defaultValue: "One emoji", bundle: .module), text: $emoji)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("iconPicker.emoji")
            Button(String(localized: "Use Emoji", bundle: .module)) {
                if let value = WorkspaceIcon.emoji(emoji) { pick(value) }
            }
            .disabled(WorkspaceIcon.emoji(emoji) == nil)
        }
        .padding(.horizontal, 20)
    }

    private func cell(_ name: String) -> some View {
        let chosen = workspace.icon == name
        return Button {
            pick(name)
        } label: {
            Image(systemName: name)
                .font(.title2)
                .frame(width: 52, height: 52)
                .foregroundStyle(theme.colors.label.color)
                .background(theme.colors.label.color.opacity(chosen ? 0.18 : 0.06), in: .rect(cornerRadius: 10, style: .continuous))
                .overlay {
                    if chosen {
                        RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(theme.colors.label.color.opacity(0.6), lineWidth: 2)
                    }
                }
        }
        .buttonStyle(.cmuxPressFill)
        .accessibilityLabel(name)
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .accessibilityIdentifier("iconPicker.symbol.\(name)")
    }

    private func pick(_ icon: String?) {
        choose(icon)
        dismiss()
    }
}
#endif
