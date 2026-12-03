import CmuxDesignSystem
import CmuxDomain
import CmuxFeatureKit
import SwiftUI

// What a Chief and a workspace push until their real screens land (the Messages-style
// conversation and the Safari-style tabs). Both say plainly what they do not show yet.

struct ChiefDetailScreen: View {
    let chief: Chief

    var body: some View {
        EmptyStateView(
            symbol: "message",
            title: chief.name,
            message: "This build lists your Chiefs. The conversation arrives in the next build."
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.bg)
        .navigationTitle(chief.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
    }
}

struct WorkspaceDetailScreen: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let workspace: Workspace

    var body: some View {
        List {
            Section {
                ForEach(workspace.tabs) { tab in
                    GutterRow(column: .grouped(dynamicTypeSize)) {
                        Image(systemName: Self.symbol(for: tab.kind))
                            .foregroundStyle(Palette.label2)
                            .accessibilityHidden(true)
                    } content: {
                        RowText(title: tab.title, subtitle: tab.subtitle)
                    }
                }
            } header: {
                Text(workspace.tabs.count == 1 ? "1 tab" : "\(workspace.tabs.count) tabs")
            } footer: {
                Text("This build lists a workspace's tabs. Opening one arrives in a following build.")
            }
        }
        .scrollContentBackground(.hidden)
        .background(Palette.bgGrouped)
        .navigationTitle(workspace.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
    }

    static func symbol(for kind: WorkspaceTab.Kind) -> String {
        switch kind {
        case .terminal: "terminal"
        case .browser: "globe"
        case .agentChat: "bubble.left.and.text.bubble.right"
        }
    }
}
