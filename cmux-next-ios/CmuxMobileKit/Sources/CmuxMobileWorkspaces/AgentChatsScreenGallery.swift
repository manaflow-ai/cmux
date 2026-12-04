#if DEBUG && os(iOS)
import CmuxMobileModel
import SwiftUI

/// The Agent Chats list under the screen's own top bar (``AgentChatsTopBar``): its title, search
/// field, Filter menu and Stop All Agents with the screen's confirmation, on the gallery's fixed chats
/// (``AgentChatsGallery``'s `pages`: chat-1 works, chat-2 needs you). For the top bar's captures
/// (`-cmux-mobile-paged-lab agentchats:screen`, AgentChatsTopBarCaptureUITests).
public struct AgentChatsScreenGallery: View {
    @State private var model: AgentChatsModel
    /// Held here: the model keeps its backend weakly.
    @State private var backend: GalleryChatsBackend
    @State private var confirmingStopAll = false

    public init() {
        let backend = GalleryChatsBackend(scenario: "pages")
        _backend = State(initialValue: backend)
        _model = State(initialValue: AgentChatsModel(macID: "gallery", backend: backend, memory: nil))
    }

    public var body: some View {
        @Bindable var model = model
        NavigationStack {
            Group {
                if model.phase == .loaded {
                    AgentChatsList(model: model, macName: "Studio Mac", openHere: { _ in nil }, openNew: { _ in nil })
                } else {
                    ProgressView()
                }
            }
            .navigationTitle(model.scope == .archived ? "Archived Chats" : "Agent Chats")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $model.query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search chats")
            .toolbar {
                AgentChatsTopBar.items(model: model, confirmingStopAll: $confirmingStopAll)
            }
            // The screen's confirmation, as AgentChatsScreen asks it.
            .confirmationDialog("Stop \(model.activeChats.count) agents on Studio Mac?", isPresented: $confirmingStopAll,
                                titleVisibility: .visible) {
                Button("Stop All Agents", role: .destructive) { Task { await model.stopAll() } }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Each agent stops its current turn. Its chat stays.")
            }
        }
        .task { await model.load() }
    }
}
#endif
