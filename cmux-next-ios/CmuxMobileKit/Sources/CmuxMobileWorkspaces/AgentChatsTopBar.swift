#if os(iOS)
import CmuxMobileModel
import SwiftUI

/// The Agent Chats list's top bar items (Search Agent Chats): the Filter menu, which picks Chats or
/// Archived, and Stop All Agents. Built inside the screen's body, so the screen observes what they
/// read; its DEBUG gallery (``AgentChatsScreenGallery``) draws the same items.
enum AgentChatsTopBar {
    /// - Parameter confirmingStopAll: Set when Stop All Agents is chosen; the screen asks first.
    @ToolbarContentBuilder
    static func items(model: AgentChatsModel, confirmingStopAll: Binding<Bool>) -> some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Picker("Show", selection: Binding(get: { model.scope }, set: { model.scope = $0 })) {
                    ForEach(AgentChatScope.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.inline)
                Section {
                    // The Mac's Stop All Agents: every chat working now on this Mac.
                    Button("Stop All Agents", systemImage: "stop.circle", role: .destructive) { confirmingStopAll.wrappedValue = true }
                        .disabled(model.activeChats.isEmpty || model.stoppingAll)
                        .accessibilityIdentifier("agentChats.stopAll")
                }
            } label: {
                Label("Filter", systemImage: model.scope == .archived ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease")
            }
            .accessibilityLabel("Filter")
            .accessibilityIdentifier("agentChats.filter")
        }
    }
}
#endif
