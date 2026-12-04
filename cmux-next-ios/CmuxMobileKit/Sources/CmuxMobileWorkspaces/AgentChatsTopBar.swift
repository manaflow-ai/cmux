#if os(iOS)
import CmuxMobileModel
import SwiftUI

/// The Agent Chats list's top bar items (Search Agent Chats): Stop All Agents, its own button, and the
/// Filter menu, which only picks Chats or Archived. Stop All Agents sat inside Filter, under the
/// picker, where nobody looks for a command (the Mac's is its own command, never under a filter).
/// Built inside the screen's body, so the screen observes what they read; its DEBUG gallery
/// (``AgentChatsScreenGallery``) draws the same items. Main actor: it reads the model's main-actor state.
@MainActor
enum AgentChatsTopBar {
    /// - Parameter confirmingStopAll: Set when Stop All Agents is chosen; the screen asks first.
    @ToolbarContentBuilder
    static func items(model: AgentChatsModel, confirmingStopAll: Binding<Bool>) -> some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            // The Mac's Stop All Agents: every chat working now on this Mac.
            Button("Stop All Agents", systemImage: "stop.circle", role: .destructive) { confirmingStopAll.wrappedValue = true }
                .disabled(model.activeChats.isEmpty || model.stoppingAll)
                .accessibilityIdentifier("agentChats.stopAll")
        }
        // A command and a filter: two controls, not one glass group.
        ToolbarSpacer(.fixed, placement: .topBarTrailing)
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Picker("Show", selection: Binding(get: { model.scope }, set: { model.scope = $0 })) {
                    ForEach(AgentChatScope.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.inline)
            } label: {
                Label("Filter", systemImage: model.scope == .archived ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease")
            }
            .accessibilityLabel("Filter")
            .accessibilityIdentifier("agentChats.filter")
        }
    }
}
#endif
