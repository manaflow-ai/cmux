#if DEBUG && os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import SwiftUI

/// Where Move to Cloud and Bring Back Local go on a phone, drawn with the Chats list's own rows
/// and fixed chats (`-cmux-mobile-recovery-gallery chatmove`), with the row states they make:
/// - A: the Chats row's long-press menu (shipped), as the Mac's agentChat right-click;
/// - B: the open chat's title menu (shipped as the chat tab's menu item), where a chat open on
///   the phone always has a tab on the Mac, which the Mac's move needs;
/// - C: a leading swipe action on the Chats row (not shipped: hidden, and a full swipe would start
///   a move of a whole chat by accident).
public struct AgentChatMoveGallery: View {
    public init() {}

    private static let local = AgentChatListing(id: "g-local", title: "Fix the login redirect", harness: "claude",
                                                cwd: "/Users/aziz/cmux", status: "running", updatedAt: Date().addingTimeInterval(-90),
                                                archived: false)
    private static let cloud = AgentChatListing(id: "g-cloud", title: "Bump the parser to 2.4", harness: "codex",
                                                cwd: "/Users/aziz/parser", status: "idle", updatedAt: Date().addingTimeInterval(-3600),
                                                archived: false, movedTo: "cloud-vm-7", moveEpoch: 1)
    private static let third = AgentChatListing(id: "g-third", title: "Why is CI slow on arm64?", harness: "claude",
                                                cwd: "/Users/aziz/ci", status: "idle", updatedAt: Date().addingTimeInterval(-7200),
                                                archived: false)

    public var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                label("Row states: moving, bringing back, in the Cloud")
                list {
                    AgentChatRow(chat: Self.local, busy: false, moving: .toCloud)
                    AgentChatRow(chat: Self.cloud, busy: false, moving: .toLocal)
                    AgentChatRow(chat: Self.cloud, busy: false)
                }
                label("A · picked · Chats row long-press menu")
                list {
                    ForEach([Self.local, Self.cloud], id: \.id) { chat in
                        AgentChatRow(chat: chat, busy: false)
                            .contextMenu {
                                Button("Open in This Workspace", systemImage: "plus.square.on.square") {}
                                Button("Open in New Workspace", systemImage: "rectangle.stack.badge.plus") {}
                                Divider()
                                moveButton(chat)
                                Divider()
                                Button("Archive", systemImage: "archivebox") {}
                            }
                            .accessibilityIdentifier("chatMoveGallery.a.\(chat.id)")
                    }
                }
                label("B · picked · open chat's title menu")
                Menu {
                    Button("Files and Artifacts", systemImage: "folder") {}
                    Button("Session Info", systemImage: "info.circle") {}
                    Section {
                        Button("Fork Conversation…", systemImage: "arrow.triangle.branch") {}
                        moveButton(Self.local)
                        Button("Archive", systemImage: "archivebox") {}
                    }
                } label: {
                    VStack(spacing: 1) {
                        Text(Self.local.displayTitle).font(.headline).lineLimit(1)
                        Text("Claude · cmux").font(.footnote).foregroundStyle(.secondary)
                    }
                    .foregroundStyle(.primary)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity)
                }
                .menuOrder(.fixed)
                .accessibilityIdentifier("chatMoveGallery.b.title")
                label("C · leading swipe on the Chats row")
                list {
                    ForEach([Self.third, Self.cloud], id: \.id) { chat in
                        AgentChatRow(chat: chat, busy: false)
                            .swipeActions(edge: .leading, allowsFullSwipe: false) {
                                moveButton(chat).tint(.blue)
                            }
                            .accessibilityIdentifier("chatMoveGallery.c.\(chat.id)")
                    }
                }
            }
            .padding(.vertical, 60)
        }
        .accessibilityIdentifier("chatMoveGallery")
        .background(CmuxMobileTheme.standard.colors.bg.color)
    }

    private func moveButton(_ chat: AgentChatListing) -> some View {
        let move = AgentChatMove.offered(for: chat)
        return Button(move.title, systemImage: move.systemImage) {}
    }

    private func list(@ViewBuilder _ rows: () -> some View) -> some View {
        List { rows() }
            .listStyle(.insetGrouped)
            .scrollDisabled(true)
            .frame(height: 250)
    }

    private func label(_ text: String) -> some View {
        Text(text).font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 20)
    }
}
#endif
