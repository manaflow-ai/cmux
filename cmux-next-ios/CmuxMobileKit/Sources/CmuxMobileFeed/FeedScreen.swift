#if os(iOS)
import CmuxMobileAgentChat
import CmuxMobileDesign
import CmuxMobileMarkdown
import CmuxMobileModel
import CmuxSpinner
import SwiftUI

/// SPEC 8.1 Feed tab: an X-style live timeline of agent events across every
/// workspace and tab, newest at the top. Selecting a cell opens that tab's chat.
public struct FeedScreen<SidebarItem: ToolbarContent>: View {
    let sidebarItem: SidebarItem
    let reconnect: @MainActor () async -> Void
    @State private var store = FeedStore.shared
    @Binding private var path: [AgentChatDestination]
    /// The list's scroll commands, whether it shows its top, and the events that arrived above the reader.
    @State private var list = FeedListControl()
    @State private var swipe = FeedSwipeCoordinator()
    /// Why Clear All Notifications failed, shown once.
    @State private var clearFailure: String?
    /// Why Mark All Notifications as Read failed on a Mac, shown once.
    @State private var markFailure: String?
    @State private var rowContext = FeedRowContext(store: FeedStore.shared)
    @Environment(AppStore.self) private var appStore
    @Environment(\.openURL) private var openURL
    #if DEBUG
    private let director = DemoDirector.shared
    #endif

    /// `path`: the Feed's navigation stack, owned by the shell so the team
    /// drawer pan stays off while a chat is pushed (the back swipe wins).
    public init(path: Binding<[AgentChatDestination]>, reconnect: @escaping @MainActor () async -> Void = {}, @ToolbarContentBuilder sidebarItem: () -> SidebarItem) {
        _path = path
        self.reconnect = reconnect
        self.sidebarItem = sidebarItem()
        WebMarkdownRenderer.shared.prewarm(count: 2)
    }

    public var body: some View {
        NavigationStack(path: $path) {
            // Keep the SwiftUI overlay coordinate space inside the safe area while the
            // UIKit collection itself extends under the navigation and tab bars.
            Color.clear
                .background {
                    // UIKit rows (FeedRowCell), laid out off the main thread (verify/feed-perf-20261022.md).
                    FeedCollection(
                        items: store.visibleItems, context: rowContext, swipe: swipe, control: list,
                        header: AnyView(header), headerSignature: AnyHashable(headerSignature),
                        headerContent: AnyHashable(store.needsYouCount)
                    )
                    .ignoresSafeArea(.container, edges: .vertical)
                }
            .overlay(alignment: .bottom) { DoneUndoBar(store: store) }
            .overlay(alignment: .top) { newPill }
            .overlay(alignment: .topTrailing) { cachedAsOf }
            #if DEBUG
            .overlay(alignment: .bottomLeading) { if FeedWebCensusProbe.isEnabled { FeedWebCensusProbe() } }
            #endif
            .background(Color.cmuxMobileBackground)
            .navigationTitle("Feed")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                sidebarItem
                ToolbarItem(placement: .topBarTrailing) { FeedFilterMenu(store: store, clearFailure: $clearFailure, markFailure: $markFailure) }
            }
            .agentChatDestinations()
            .alert("Couldn't clear notifications", isPresented: Binding(get: { clearFailure != nil }, set: { if !$0 { clearFailure = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(clearFailure ?? "")
            }
            .alert("Couldn't mark notifications as read", isPresented: Binding(get: { markFailure != nil }, set: { if !$0 { markFailure = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(markFailure ?? "")
            }
        }
        .onAppear {
            rowContext.open = { open($0) }
            #if DEBUG
            FeedStressRig.shared.start(store: store)
            // Screenshot rig: CMUX_MOBILE_FEED_SHOT_EVENT=<event id> scrolls that event to the top.
            if let event = ProcessInfo.processInfo.environment["CMUX_MOBILE_FEED_SHOT_EVENT"], !event.isEmpty {
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(1.5))
                    DemoDirector.shared.post(.feedScroll(toEvent: event))
                    // CMUX_MOBILE_FEED_SHOT_STACK=<event id>: then opens the stack that event leads.
                    if let stack = ProcessInfo.processInfo.environment["CMUX_MOBILE_FEED_SHOT_STACK"], !stack.isEmpty {
                        try? await Task.sleep(for: .seconds(1))
                        DemoDirector.shared.post(.feedStack(event: stack, expanded: true))
                    }
                }
            }
            #endif
            FeedRouting.shared.sendPrompt = { item, text in
                guard let workspace = appStore.workspaces.first(where: { $0.id == item.workspaceID }),
                      let tab = workspace.tabs.first(where: { $0.id == item.tabID }) else {
                    // A chat with no tab in a workspace on the Mac (one the Mac started on its own):
                    // the reply was never sent, so it must not read as sent.
                    #if DEBUG
                    if let refused = FeedScreenRig.refusedLater() { return refused }
                    #endif
                    return .failed("Open this chat in cmux on the Mac to answer it.")
                }
                let mac = appStore.teams.flatMap(\.macs).first { $0.id == workspace.macID }?.name ?? "Mac"
                let chat = AgentSessionDirectory.shared.store(workspace: workspace, tab: tab, macName: mac)
                chat.send(prompt: text)
                return .sent(chat)
            }
        }
        #if DEBUG
        .onChange(of: director.serial) { runDemoCommand() }
        #endif
    }

    private func open(_ item: FeedItem) {
        store.markRead(item.id)
        // A Mac Feed request (a PR held for trial) opens its page.
        if let link = item.link {
            openURL(link)
            return
        }
        // A terminal agent's event opens its terminal tab (Workspaces), not a chat.
        if item.opensTerminal, let openTerminal = FeedRouting.shared.openTerminal {
            openTerminal(item)
            return
        }
        path.append(AgentChatDestination(workspaceID: item.workspaceID, tabID: item.tabID))
    }

    /// What can change the list header's height: it is measured again only when this changes (a
    /// chip's count or the selected chip redraw in place; the header cell re-reads its view).
    private var headerSignature: [String] {
        [store.refreshError ?? "", "\(store.visibleItems.isEmpty)", "\(store.syncState)", "\(store.needsYouCount > 0)", store.filter.rawValue]
    }

    /// The filter chips, a refresh error and an empty or connecting state, above the events.
    private var header: some View {
        VStack(spacing: 0) {
            chips
            if let refreshError = store.refreshError {
                refreshErrorRow(refreshError)
            }
            switch FeedEmptyBody.resolve(isEmpty: store.visibleItems.isEmpty, sync: store.syncState,
                                         filter: store.filter, known: store.hasKnownData) {
            case .connecting: connectingState
            case .noEvents: noEventsState
            case nil: EmptyView()
            }
        }
        .frame(maxWidth: .infinity)
        .background(Color.cmuxMobileBackground)
        .environment(appStore)
    }

    private var chips: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(FeedFilter.allCases, id: \.self) { filter in
                    Button {
                        withAnimation(.cmuxMobileSnap.unlessReduceMotion) { store.filter = filter }
                    } label: {
                        HStack(spacing: 10) {
                            Text(filter.rawValue)
                            if filter == .needsYou, store.needsYouCount > 0 {
                                Text("\(store.needsYouCount)")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(Color.cmuxMobileOnAccent)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .frame(minWidth: 18, minHeight: 18)
                                    .background(Color.cmuxMobileAccent, in: .capsule)
                                    .contentTransition(.numericText())
                            }
                        }
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        // Grows with Dynamic Type: at AX sizes the text and badge stay inside the capsule.
                        .frame(minHeight: 36)
                        .cmuxMobilePressBackground(store.filter == filter ? Color.cmuxMobileFillSelected : Color.clear, in: .capsule)
                        // 44 pt target around the 36 pt capsule.
                        .frame(minHeight: 44)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.cmuxPressFillInLabel)
                    .accessibilityAddTraits(store.filter == filter ? .isSelected : [])
                }
            }
            // 16 pt: the first chip's capsule shares a left edge with the rows' avatars
            // (FeedRowLayout's avatar x) and the navigation bar's leading button.
            .padding(.horizontal, 16)
        }
        .scrollIndicators(.hidden)
        .trailingOverflowFade(width: 32)
        .padding(.vertical, 2)
        .sensoryFeedback(.selection, trigger: store.filter)
    }

    private func refreshErrorRow(_ message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(.secondary)
            Text(message).font(.footnote).foregroundStyle(.secondary)
            Spacer(minLength: 8)
            RetryButton { await store.retry(reconnect: reconnect) }
                .accessibilityIdentifier("feed.retry")
            Button {
                store.clearRefreshError()
            } label: {
                Image(systemName: "xmark").font(.footnote.weight(.semibold)).frame(width: 28, height: 28)
            }
            .buttonStyle(.cmuxPressFill)
            .accessibilityLabel("Dismiss")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .accessibilityElement(children: .combine)
    }

    /// Rows a cold open painted from the relay cache (RFD 0142 R2) say so, and since when, until
    /// the live link replaces them. An overlay, so nothing below it moves when it goes.
    @ViewBuilder
    private var cachedAsOf: some View {
        if let asOf = store.cachedAsOf {
            Text("As of \(asOf, style: .time)")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(.thinMaterial, in: .capsule)
                .padding(.trailing, 12)
                .padding(.top, 4)
                .allowsHitTesting(false)
                .accessibilityIdentifier("feed.cachedAsOf")
                .transition(.opacity)
        }
    }

    @ViewBuilder
    private var newPill: some View {
        let count = list.newAbove + store.unseenNewIDs.count
        // The pill stays through its jump: had it gone at the tap, a second tap on the same spot
        // reached the row moving under it mid-jump. Its count clears (and it goes) once the top holds.
        if count > 0, !list.atTop || list.jumpingToTop {
            Button {
                list.scrollToTop()
            } label: {
                Label("\(count) new", systemImage: "arrow.up")
                    .font(.footnote.weight(.semibold))
                    .padding(.horizontal, 14)
                    .frame(height: 36)
                    // The whole capsule takes the tap: a plain button's padding is not hit-testable,
                    // so a tap on the glass around the text fell through to the row under the pill.
                    .contentShape(.capsule)
            }
            .buttonStyle(.cmuxPressGlass)
            .glassEffect(.regular.interactive(), in: .capsule)
            .accessibilityIdentifier("feed.newPill")
            .padding(.top, 8)
            .transition(.offset(y: -12).combined(with: .opacity))
        }
    }

    /// No events known yet and the Mac has not answered: not "Nothing yet".
    private var connectingState: some View {
        VStack(spacing: 10) {
            CmuxSpinner()
            Text("Connecting to your Mac…")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .padding(.top, 160)
        .accessibilityIdentifier("feed.connecting")
        .placeholderBound("feed.connecting", .milliseconds(0))
    }

    private var noEventsState: some View {
        VStack(spacing: 6) {
            Image(systemName: store.filter == .all ? "bubble.left.and.text.bubble.right" : "line.3.horizontal.decrease")
                .font(.system(size: 28))
                .padding(.bottom, 10)
                .accessibilityHidden(true)
            Text(store.filter == .all ? "No events" : "No matching events").font(.headline)
            Text(store.filter == .all ? "Agent updates, questions and finished tasks show up here." : "Try another filter.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 300)
            if store.filter != .all {
                Button("Show all") { store.filter = .all }
                    .buttonStyle(CmuxMobileCapsuleButtonStyle(.primary))
                    .padding(.top, 14)
            }
        }
        .padding(.top, 160)
    }

    #if DEBUG
    private func runDemoCommand() {
        guard let command = director.command else { return }
        switch command {
        case .feedScroll(let id):
            list.scrollTo(id: id)
        case .feedScrollTop:
            list.scrollToTop()
            store.clearUnseen()
        case .feedOpen(let id):
            if let item = store.items.first(where: { $0.id == id }) { open(item) }
        case .feedSwipeAction(let id, let action):
            swipe.demoPerform = (id, action)
            swipe.demoSerial += 1
        case .feedExpand, .feedReply, .answerQuestion, .feedStack:
            list.demo(command)
        default:
            break
        }
    }
    #endif
}
/// The Filter menu. It reads neither the Feed's items nor the workspaces itself: the
/// sections that do are their own views, built when the menu shows them, so a busy Mac's
/// tree updates (titles, status, several a second) and new Feed items never rebuild the
/// navigation bar's menu, or a toggle per workspace, while the Feed scrolls.
struct FeedFilterMenu: View {
    @Bindable var store: FeedStore
    /// Why Clear All Notifications failed (the screen's alert).
    @Binding var clearFailure: String?
    /// Why Mark All Notifications as Read failed (the screen's alert).
    @Binding var markFailure: String?

    var body: some View {
        #if DEBUG
        let _ = FeedMenuProbe.shared.menuBodies += 1
        #endif
        Menu {
            Picker("Show", selection: $store.filter) {
                ForEach(FeedFilter.allCases, id: \.self) { Text($0.rawValue) }
            }
            .pickerStyle(.inline)
            // The Mac's Mark All Notifications as Read (NotificationActionCatalog): every Feed
            // event here, and every tab each linked Mac shows unread (`ack-tab-notifications`).
            Section {
                FeedMarkAllReadButton(store: store, markFailure: $markFailure)
            }
            if let clear = FeedRouting.shared.clearAllNotifications {
                // The Mac's Clear All Notifications: its notification ledger, as its panel's Clear All.
                Section {
                    Button("Clear All Notifications", systemImage: "clear", role: .destructive) {
                        Task {
                            do { try await clear() } catch {
                                clearFailure = UserFacingError.message(error)
                            }
                        }
                    }
                    .accessibilityIdentifier("feed.clearAllNotifications")
                }
            }
            Section("Workspaces") {
                FeedWorkspaceToggles(store: store)
            }
        } label: {
            Label("Filter", systemImage: "line.3.horizontal.decrease")
        }
        .accessibilityLabel("Filter")
    }
}

/// Mark All Notifications as Read, disabled with nothing unread: its own view, reading the
/// store's `hasUnread` flag (kept with the derived lists), never a scan of every event.
struct FeedMarkAllReadButton: View {
    let store: FeedStore
    @Binding var markFailure: String?

    var body: some View {
        #if DEBUG
        let _ = FeedMenuProbe.shared.markAllBodies += 1
        #endif
        Button("Mark All Notifications as Read", systemImage: "checkmark.circle") {
            store.markAllRead()
            guard let mark = FeedRouting.shared.markAllNotificationsRead else { return }
            Task {
                do { _ = try await mark() } catch {
                    markFailure = UserFacingError.message(error)
                }
            }
        }
        .disabled(!store.hasUnread && FeedRouting.shared.markAllNotificationsRead == nil)
        .accessibilityIdentifier("feed.markAllRead")
    }
}

/// One toggle per workspace (mute its events): its own view, so only the open menu reads
/// the workspaces, which change on every Mac tree update.
private struct FeedWorkspaceToggles: View {
    let store: FeedStore
    @Environment(AppStore.self) private var appStore

    var body: some View {
        ForEach(appStore.workspaces) { workspace in
            Toggle(workspace.title, isOn: Binding(
                get: { !store.mutedWorkspaces.contains(workspace.id) },
                set: { on in
                    if on { store.mutedWorkspaces.remove(workspace.id) } else { store.mutedWorkspaces.insert(workspace.id) }
                }
            ))
        }
    }
}

#if DEBUG
/// How often the Feed's filter menu and its Mark All Read button built their bodies (tests: a
/// Feed change that moves neither the filter, the mutes nor the unread flag builds neither).
@MainActor
final class FeedMenuProbe {
    static let shared = FeedMenuProbe()
    var menuBodies = 0
    var markAllBodies = 0
}

@MainActor
enum FeedScreenRig {
    static let scroller = FeedAutoScroller(config: FeedStressRig.shared.config)
    /// UI tests: CMUX_MOBILE_FEED_REPLY_REFUSAL takes a reply to an event with no chat on a Mac and refuses it
    /// later, as a Mac's refusal arrives after the send (``refusedLater()``): `<seconds>` after the send, or
    /// `signal` when the test posts the Darwin notification ``refuseSignal`` (`RigSignal` in the UI tests).
    /// A test reads the closed row first and then refuses: a timer from the send raced the close, and on a
    /// slow simulator (654cd906, 5.1 s from Send to the read) the line had come before the row was read.
    static let replyRefusal = ProcessInfo.processInfo.environment["CMUX_MOBILE_FEED_REPLY_REFUSAL"]
    static let refuseSignal = "dev.cmux.mobile.rig.feed-reply-refuse"
    /// The chats waiting for ``refuseSignal``.
    private static var waitingRefusal: [AgentChatStore] = []
    private static let signalToken = NSObject()
    private static let listening: Void = {
        // The callback may come on any thread; it hops to the main actor.
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), Unmanaged.passUnretained(signalToken).toOpaque(),
                                        { _, _, _, _, _ in
                                            DispatchQueue.main.async {
                                                MainActor.assumeIsolated {
                                                    for chat in FeedScreenRig.waitingRefusal { FeedScreenRig.refuse(chat) }
                                                    FeedScreenRig.waitingRefusal = []
                                                }
                                            }
                                        },
                                        refuseSignal as CFString, nil, .deliverImmediately)
    }()

    /// A reply sent to a chat that refuses it later (``replyRefusal``): its refusal line comes under the
    /// reply after the row has closed its field. Nil without the rig.
    static func refusedLater() -> FeedRouting.ReplyOutcome? {
        guard let refusal = replyRefusal, refusal == "signal" || Double(refusal) != nil else { return nil }
        let summary = AgentSessionSummary(id: "feed-refusal", name: "Refusal", harness: "codex", agentName: "Codex", cwd: "~",
                                          workspaceTitle: "cmux", macName: "Mac")
        let chat = AgentChatStore(source: StartingAgentSource(summary: summary))
        if refusal == "signal" {
            _ = listening
            waitingRefusal.append(chat)
        } else if let delay = Double(refusal) {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(delay))
                refuse(chat)
            }
        }
        return .sent(chat)
    }

    private static func refuse(_ chat: AgentChatStore) {
        chat.clientError = "The Mac did not take this reply."
    }
}
#endif

/// "Marked done" with Undo for a few seconds after a Done swipe (Mail's undo bar).
private struct DoneUndoBar: View {
    let store: FeedStore

    var body: some View {
        ZStack {
            if let id = store.lastDoneID {
                HStack(spacing: 14) {
                    Label("Marked done", systemImage: "checkmark.circle")
                        .font(.subheadline.weight(.medium))
                    Button("Undo") { withAnimation(.cmuxMobileSmooth.unlessReduceMotion) { store.undoDone() } }
                        .font(.subheadline.weight(.semibold))
                }
                .padding(.horizontal, 18)
                .frame(height: 44)
                .glassEffect(.regular.interactive(), in: .capsule)
                // Swipe down or sideways to dismiss (it came from the bottom); a tap is Undo's.
                .cmuxMobileDismissibleToast(entry: .bottom, announcement: "Marked done", tapDismisses: false) {
                    if store.lastDoneID == id { withAnimation(.cmuxMobileSmooth.unlessReduceMotion) { store.clearDone() } }
                }
                .padding(.bottom, 12)
                .transition(.offset(y: 16).combined(with: .opacity))
                .task(id: id) {
                    try? await Task.sleep(for: .seconds(4))
                    if store.lastDoneID == id { withAnimation(.cmuxMobileSmooth.unlessReduceMotion) { store.clearDone() } }
                }
            }
        }
        .animation(.cmuxMobileSnappy.unlessReduceMotion, value: store.lastDoneID)
    }
}
#endif

/// What an empty Feed shows under its chips: before the Mac has answered, a spinner and
/// "Connecting to your Mac…", not "Nothing yet".
enum FeedEmptyBody: Equatable {
    case connecting, noEvents

    /// `known`: the account's cached snapshot or a live result already said what the Feed holds,
    /// so an empty Feed is truly empty even while the Mac reconnects.
    static func resolve(isEmpty: Bool, sync: FeedStore.SyncState, filter: FeedFilter,
                        known: Bool = false) -> FeedEmptyBody? {
        guard isEmpty else { return nil }
        if sync == .connecting, !known { return .connecting }
        return .noEvents
    }
}
