#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import Observation
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// Drafts: a quiet notepad on this iPhone for tasks and ideas while no Mac can take them
/// (``PhoneDraftStore``). Workspaces offers it under its offline note ("Write a Draft"), in the compose
/// panel once drafts exist, and as "N Drafts to Send" beside the compose button when a Mac is back.
/// A draft goes to a Mac as a new agent chat with the draft in its message box, so the person reads it
/// over once more and sends it themselves.
///
/// It stands on its own: plain text on disk, no composer behind it.
struct PhoneDraftsSheet: Identifiable, Hashable {
    /// Open on a new draft (pushed over the list), else on the list.
    var startsNew: Bool
    var id: Bool { startsNew }
}

/// Where a draft can go now: each Mac that starts agent chats, with its folders
/// (``NewAgentChatDestination``). Empty while no Mac can take one.
struct PhoneDraftSending {
    var destinations: [NewAgentChatDestination]
    var displayName: (MacDevice) -> String
    /// Starts the agent chat with the draft in its message box (``WorkspacesList/startAgentChat(with:directory:on:)``).
    var send: (PhoneDraft, String, String) -> Void

    var isEmpty: Bool { destinations.isEmpty }
}

/// The drafts list, in a sheet, with each draft's editor pushed over it.
struct PhoneDraftsScreen: View {
    let store: PhoneDraftStore
    let sending: PhoneDraftSending
    /// New drafts wait for a Mac when none is online as they are written.
    let noMacOnline: Bool
    @State private var path: [String]
    @Environment(\.dismiss) private var dismiss

    init(store: PhoneDraftStore, sending: PhoneDraftSending, noMacOnline: Bool, startsNew: Bool) {
        self.store = store
        self.sending = sending
        self.noMacOnline = noMacOnline
        _path = State(initialValue: startsNew ? [Self.newID()] : [])
    }

    static func newID() -> String { UUID().uuidString.lowercased() }

    var body: some View {
        NavigationStack(path: $path) {
            content
                .navigationTitle("Drafts")
                .navigationBarTitleDisplayMode(.inline)
                .navigationSubtitle(subtitle)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Done") { dismiss() }
                            .accessibilityIdentifier("drafts.done")
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            path.append(Self.newID())
                        } label: {
                            Label("New Draft", systemImage: "square.and.pencil")
                        }
                        .accessibilityIdentifier("drafts.new")
                    }
                }
                .navigationDestination(for: String.self) { id in
                    PhoneDraftEditor(store: store, id: id, sending: sending, noMacOnline: noMacOnline)
                }
        }
    }

    private var subtitle: String {
        noMacOnline ? String(localized: "On this iPhone · No Mac online") : String(localized: "On this iPhone")
    }

    @ViewBuilder private var content: some View {
        if store.drafts.isEmpty {
            EmptyState(symbol: "square.and.pencil", title: "No Drafts",
                       message: "Write down tasks and ideas while your Macs are away. They stay on this iPhone until you send them.",
                       primaryTitle: "Write a Draft", primary: { path.append(Self.newID()) })
                .accessibilityIdentifier("drafts.empty")
        } else {
            List {
                Section {
                    ForEach(store.drafts) { draft in
                        NavigationLink(value: draft.id) {
                            PhoneDraftRow(draft: draft)
                        }
                        .accessibilityIdentifier("drafts.row")
                        .contextMenu { PhoneDraftActions(draft: draft, store: store, sending: sending) }
                        .swipeActions(edge: .trailing) {
                            Button("Delete", systemImage: "trash", role: .destructive) { store.delete(draft.id) }
                        }
                    }
                } footer: {
                    if store.lastWriteFailed {
                        Text("Couldn't save drafts on this iPhone. Free some storage, then edit a draft to try again.")
                            .foregroundStyle(theme.colors.dangerText)
                    }
                }
            }
            .listStyle(.insetGrouped)
        }
    }
}

/// A draft in the list: its first line, then the rest, then when it was edited, and a dot while it waits
/// for a Mac.
struct PhoneDraftRow: View {
    let draft: PhoneDraft

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(draft.title)
                .font(.body.weight(.semibold))
                .foregroundStyle(theme.colors.label)
                .lineLimit(2)
            if !draft.preview.isEmpty {
                Text(draft.preview)
                    .font(theme.type.rowSubtitle)
                    .foregroundStyle(theme.colors.label2)
                    .lineLimit(2)
            }
            HStack(spacing: 6) {
                Text(draft.updatedAt, format: .relative(presentation: .named))
                if draft.waitsForMac {
                    Circle()
                        .fill(theme.colors.accent.color)
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                    Text("Waiting for a Mac")
                }
            }
            .font(.caption)
            .foregroundStyle(theme.colors.label3)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

/// Copy, Share, Start Agent Chat and Delete: a row's menu and the editor's.
struct PhoneDraftActions: View {
    let draft: PhoneDraft
    let store: PhoneDraftStore
    let sending: PhoneDraftSending
    var deleted: () -> Void = {}

    var body: some View {
        if !sending.isEmpty {
            PhoneDraftSendMenu(draft: draft, sending: sending)
        }
        Button("Copy", systemImage: "doc.on.doc") {
            UIPasteboard.general.string = draft.text
            theme.haptics.impactLight()
        }
        ShareLink(item: draft.text) { Label("Share…", systemImage: "square.and.arrow.up") }
        Button("Delete", systemImage: "trash", role: .destructive) {
            store.delete(draft.id)
            deleted()
        }
    }
}

/// Start Agent Chat ▸ a folder (under each Mac's name when there are several).
struct PhoneDraftSendMenu: View {
    let draft: PhoneDraft
    let sending: PhoneDraftSending
    /// The editor's bottom bar: its words, not just a symbol (a bar shows a Label's icon alone).
    var spelledOut = false

    var body: some View {
        Menu {
            if sending.destinations.count == 1, let only = sending.destinations.first {
                Section("On \(sending.displayName(only.mac))") { folders(only) }
            } else {
                ForEach(sending.destinations) { destination in
                    Section(sending.displayName(destination.mac)) { folders(destination) }
                }
            }
        } label: {
            if spelledOut {
                HStack(spacing: 6) {
                    Image(systemName: "bubble.left.and.bubble.right")
                    Text("Start Agent Chat")
                }
                .font(.body.weight(.semibold))
                .fixedSize()
            } else {
                Label("Start Agent Chat", systemImage: "bubble.left.and.bubble.right")
            }
        }
        .accessibilityLabel("Start Agent Chat")
        .accessibilityIdentifier("drafts.send")
    }

    private func folders(_ destination: NewAgentChatDestination) -> some View {
        ForEach(destination.folders, id: \.self) { directory in
            Button(WorkspaceComposeButton.folderName(directory), systemImage: "folder") {
                sending.send(draft, directory, destination.mac.id)
            }
            .accessibilityIdentifier("drafts.send.\(WorkspaceComposeButton.folderName(directory))")
        }
    }
}

/// One draft as a page of plain text, kept as it is typed. A new one opens with the keyboard up;
/// leaving it blank keeps nothing.
struct PhoneDraftEditor: View {
    let store: PhoneDraftStore
    let id: String
    let sending: PhoneDraftSending
    let noMacOnline: Bool
    @State private var text: String
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss

    init(store: PhoneDraftStore, id: String, sending: PhoneDraftSending, noMacOnline: Bool) {
        self.store = store
        self.id = id
        self.sending = sending
        self.noMacOnline = noMacOnline
        _text = State(initialValue: store.draft(id)?.text ?? "")
    }

    private var isNew: Bool { store.draft(id) == nil }

    var body: some View {
        TextEditor(text: $text)
            .font(.body)
            .focused($focused)
            .scrollContentBackground(.hidden)
            .padding(.horizontal, theme.metrics.sideMargin - 5)
            .overlay(alignment: .topLeading) {
                if text.isEmpty {
                    Text("A task for an agent, or an idea to keep")
                        .font(.body)
                        .foregroundStyle(theme.colors.label3)
                        .padding(.horizontal, theme.metrics.sideMargin)
                        .padding(.top, 8)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .background(theme.colors.bg.color.ignoresSafeArea())
            .accessibilityIdentifier("drafts.editor")
            .navigationTitle(store.draft(id)?.title ?? String(localized: "New Draft"))
            .navigationBarTitleDisplayMode(.inline)
            .onChange(of: text) { _, value in
                store.save(id: id, text: value, waitsForMac: noMacOnline)
            }
            .onAppear { if isNew { focused = true } }
            .toolbar {
                if let draft = store.draft(id) {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            PhoneDraftActions(draft: draft, store: store, sending: sending) { dismiss() }
                        } label: {
                            Label("More", systemImage: "ellipsis")
                        }
                        .accessibilityIdentifier("drafts.editor.more")
                    }
                    if !sending.isEmpty {
                        ToolbarItem(placement: .bottomBar) {
                            PhoneDraftSendMenu(draft: draft, sending: sending, spelledOut: true)
                        }
                    }
                }
            }
    }
}

/// The drafts line under the offline note over kept rows: a plain text button, under Start cmux when
/// that shows, so it never competes with getting the Mac back.
struct PhoneDraftsLine: View {
    let store: PhoneDraftStore
    let open: (Bool) -> Void

    var body: some View {
        TextCTA(PhoneDraftsLine.title(store.count)) { open(store.count == 0) }
            .accessibilityIdentifier("workspaces.drafts.line")
    }

    /// Write the first draft, or open the ones kept.
    static func title(_ count: Int) -> LocalizedStringKey {
        count == 0 ? "Write a Draft" : "^[\(count) Draft](inflect: true) on This iPhone"
    }
}

/// "2 Drafts to Send": a small glass capsule beside the compose button once a Mac is back and drafts
/// written while none was online wait (``PhoneDraft/waitsForMac``). It opens the list; closing that list
/// with a Mac online ends their wait, so the capsule leaves.
struct DraftsToSendPill: View {
    let count: Int
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: "tray.full")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(theme.colors.accent.color)
                    .symbolEffect(.bounce, value: count)
                Text("^[\(count) Draft](inflect: true) to Send")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(theme.colors.label.color)
                    .contentTransition(.numericText(value: Double(count)))
                    .lineLimit(1)
            }
            .padding(.horizontal, 16)
            .frame(height: 44)
            .contentShape(.capsule)
        }
        .buttonStyle(.cmuxPressGlass)
        .glassEffect(.regular.interactive(), in: .capsule)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .accessibilityHint("Drafts you wrote while no Mac was online")
        .accessibilityIdentifier("workspaces.draftsToSend")
    }
}

extension WorkspaceCreator {
    /// Waits until the workspace being created as `placeholderID` is made or refused, without polling:
    /// each change of its phase wakes it once.
    func settled(_ placeholderID: String) async -> Phase? {
        while true {
            let phase = phases[placeholderID]
            guard phase == .pending else { return phase }
            await withCheckedContinuation { (resume: CheckedContinuation<Void, Never>) in
                withObservationTracking {
                    _ = self.phases[placeholderID]
                } onChange: {
                    resume.resume()
                }
            }
        }
    }
}
#endif

#if os(iOS)
/// The offline states' drafts line (``EmptyState``'s text button): "Write a Draft", or "3 Drafts on
/// This iPhone".
struct OfflineDraftsOffer {
    var title: LocalizedStringKey
    var open: () -> Void
}

/// "N Drafts to Send" beside the compose button: its own view, so a draft's change re-runs only this.
struct DraftsToSendHost: View {
    let host: WorkspacesList

    var body: some View {
        let count = host.drafts.map { host.creator.availableMacs.isEmpty ? 0 : $0.waitingCount } ?? 0
        ZStack(alignment: .bottomTrailing) {
            if count > 0 {
                DraftsToSendPill(count: count) { host.openDrafts(new: false) }
                    .padding(.trailing, theme.metrics.sideMargin + WorkspaceComposeButton.size + 10)
                    .padding(.bottom, WorkspaceComposeButton.gap + (WorkspaceComposeButton.size - 44) / 2)
                    .transition(.scale(scale: 0.85, anchor: .trailing).combined(with: .opacity))
            }
        }
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .animation(WorkspaceComposeButton.openAnimation, value: count > 0)
    }
}
#endif
