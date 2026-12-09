#if os(iOS)
import CmuxMobileAgentChat
import CmuxMobileDesign
import CmuxMobileModel
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// New Workspace: the floating compose button at the bottom trailing corner of Workspaces and
/// Feed, above the tab bar, where Slack puts its compose button. It is the app's one way to start
/// a workspace (2026-12-07: the task composer and the top-right New Workspace button are gone).
///
/// A tap (or a press and hold) morphs the button into its menu as Slack's compose button does
/// (Aziz's reference recording, 2026-12-07): the glass circle grows from its corner up and across
/// into a panel nearly the screen's width, one glass shape the whole way. The panel lists the ways
/// to start, each an icon tile, a bold title and a line under it, in groups split by hairlines;
/// its bottom is New Workspace, a full-width capsule where the + was, which makes what the old
/// toolbar button's plain tap made (``WorkspaceCreator/tapStart``: an agent chat in the Mac's
/// latest project folder, else a terminal). The screen behind is not dimmed; a tap anywhere off
/// the panel, a choice, or the escape gesture folds it back into the +.
///
/// The closed button is the same Liquid Glass as the tab bar under it (Aziz, 2026-11-19: "a glass
/// button just like the tab bar for consistency"): clear glass, the symbol in `label`, no accent.
struct WorkspaceComposeButton: View {
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            Image(systemName: "plus")
                .font(.title2.weight(.medium))
                .foregroundStyle(theme.colors.label.color)
                .frame(width: WorkspaceCompose.size, height: WorkspaceCompose.size)
                .contentShape(.circle)
        }
        .buttonStyle(.cmuxPressFillCircle)
        // Hold opens it too (a long press used to be the toolbar button's menu). High priority: a
        // hold that succeeds cancels the Button's own tap.
        .highPriorityGesture(LongPressGesture(minimumDuration: 0.35).onEnded { _ in toggle() })
        .accessibilityLabel("New Workspace")
        .accessibilityHint("Shows the ways to start a workspace")
        .accessibilityIdentifier("workspaces.new")
    }
}

/// The compose button's sizes, shared with the lists under it.
public enum WorkspaceCompose {
    /// Slack's and Material's compose button: 56 pt, above the 44 pt minimum target.
    public static let size: CGFloat = 56
    /// Its gap above the tab bar.
    public static let gap: CGFloat = 12
    /// What a list under it leaves free below its last row, so that row scrolls clear of it.
    public static let room: CGFloat = size + gap
    /// The open panel's corners (Slack's panel: about 36 pt on a 440 pt wide phone).
    static let radius: CGFloat = 34
    /// The open panel's inset from the screen's sides (Slack's: about 24 pt).
    static let panelInset: CGFloat = 16
    /// The open panel's widest: never wider than a large phone's on an iPad's list column.
    static let panelWidth: CGFloat = 420
}

public extension View {
    /// The New Workspace compose button over a tab (Workspaces, Feed) and the menu it morphs into.
    ///
    /// Placement: an overlay on the tab's whole content (its `NavigationStack`), aligned bottom
    /// trailing. The tab's frame is the screen, and its bottom safe area is the tab bar, so the
    /// button sits `WorkspaceCompose.gap` above the tab bar and `sideMargin` in from the trailing
    /// edge whatever the list inside shows (rows, an empty or a loading page). The keyboard's
    /// safe area is ignored, so a keyboard never lifts it into the middle of the screen. Lists
    /// under it get `WorkspaceCompose.room` below their last row through
    /// `cmuxMobileFloatingBottomRoom`.
    ///
    /// - Parameters:
    ///   - filter: the Workspaces Mac filter: a filtered Mac is where a new workspace goes.
    ///   - atRoot: the tab shows its root page (nothing pushed); a pushed page hides the button.
    ///   - started: the workspace the menu made, to open.
    func workspaceComposeButton(creator: WorkspaceCreator, store: AppStore, filter: MacFilter, atRoot: Bool,
                                started: @escaping ([Workspace]) -> Void) -> some View {
        modifier(WorkspaceComposeHost(creator: creator, store: store, filter: filter, atRoot: atRoot, started: started))
    }
}

/// What the compose menu offers, worked out from the creator when it opens.
struct WorkspaceComposeOptions: Equatable {
    /// The Mac the menu creates on: the filtered Mac, else the preferred one. Nil: none can.
    var target: MacDevice?
    /// The Mac row is offered only under All Macs; with one Mac filtered, the filter is where the Mac changes.
    var showsMacPicker: Bool
    var sameNames: MacNameDisambiguation
    /// The target Mac's recent directories (`WorkspaceCreator.recentDirectories`).
    var recents: [String]
    /// What New Workspace starts on `target` (`WorkspaceCreator.tapStart`).
    var tap: NewWorkspaceTap?
    /// What the backend offers on `target`.
    var options: WorkspaceCreationOptions?
    /// The Macs it can create on.
    var macs: [MacDevice]
    /// New Workspace Group… can make a group on the target Mac now.
    var canNewGroup: Bool
    /// New Agent Chat ▸: each Mac whose agents are set up, with its folders.
    var agentDestinations: [NewAgentChatDestination]
    /// Browse Folders… on the target Mac (`MacFolderBrowsing.offersBrowsing`).
    var browsesFolders: Bool

    @MainActor
    static func make(creator: WorkspaceCreator, store: AppStore, filter: MacFilter, macText: MacFilterMemo) -> WorkspaceComposeOptions {
        let macs = macText.roster(store.activeTeam).visible
        let scope = MacFilter.resolve(filter.scope(in: store.activeTeam), macs: macs)
        let target = scope.newWorkspaceMac(available: creator.availableMacs, fallback: creator.targetMac)
        return WorkspaceComposeOptions(
            target: target,
            showsMacPicker: scope == .all,
            sameNames: macText.names(MacRoster.accountMacs(store.teams)),
            recents: target.map { creator.recentDirectories(on: $0.id) } ?? [],
            tap: target.map { creator.tapStart(on: $0.id) },
            options: target.map { creator.options(on: $0.id) },
            macs: creator.availableMacs,
            canNewGroup: target.map { creator.canCreateGroup(on: $0.id) } ?? false,
            agentDestinations: NewAgentChatDestination.all(creator),
            browsesFolders: target.map { creator.options(on: $0.id).directories && creator.folders.offersBrowsing(on: $0.id) } ?? false
        )
    }
}

private struct WorkspaceComposeHost: ViewModifier {
    let creator: WorkspaceCreator
    let store: AppStore
    let filter: MacFilter
    let atRoot: Bool
    let started: ([Workspace]) -> Void
    @State private var open = false
    @State private var macText = MacFilterMemo()
    @Namespace private var namespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// New Workspace Group…: the Mac it goes on.
    @State private var newGroupOnMac: MacDevice?
    @State private var groupNameText = ""

    /// On every root page; a pushed page hides it.
    private var shows: Bool { atRoot }

    /// The morph: Slack's is quick, about a quarter second, with a touch of give at the end
    /// (Reduce Motion: a short fade, no growth).
    private var morph: Animation {
        reduceMotion ? .easeInOut(duration: 0.18) : .spring(duration: 0.34, bounce: 0.14)
    }

    private var sameNames: MacNameDisambiguation { macText.names(MacRoster.accountMacs(store.teams)) }

    func body(content: Content) -> some View {
        content
            // Browse Folders: the first-use note and the folder browser, from any tab the button is on.
            .modifier(MacFolderPrompts(folders: creator.folders,
                                       startsAgents: { creator.options(on: $0).agentsInAnyFolder }) { path, macID, agent in
                begin(agent ? .agent("") : .terminal, directory: path, macID: macID)
            })
            .environment(\.cmuxMobileFloatingBottomRoom, WorkspaceCompose.room)
            .overlay {
                // Off the open panel: clear (Slack leaves the screen undimmed), but a tap folds it.
                Color.clear
                    .contentShape(.rect)
                    .ignoresSafeArea()
                    .allowsHitTesting(open)
                    .onTapGesture { setOpen(false) }
                    .accessibilityHidden(true)
                    .accessibilityIdentifier("workspaces.compose.scrim")
            }
            .overlay {
                // A full-size layer that ignores the keyboard (so its bottom stays the tab bar's
                // edge with a keyboard up), the button at its bottom trailing corner. Only the
                // button and its panel take touches.
                GeometryReader { proxy in
                    ZStack(alignment: .bottomTrailing) {
                        Color.clear.allowsHitTesting(false)
                        if shows {
                            morphing(proxy.size)
                                .padding(.trailing, open ? WorkspaceCompose.panelInset : theme.metrics.sideMargin)
                                .padding(.bottom, WorkspaceCompose.gap)
                                .transition(.scale(scale: 0.6).combined(with: .opacity))
                        }
                    }
                    .frame(width: proxy.size.width, height: proxy.size.height)
                }
                .ignoresSafeArea(.keyboard, edges: .bottom)
            }
            .animation(theme.motion.snap.animation.unlessReduceMotion, value: shows)
            .onChange(of: shows) { _, shows in if !shows { open = false } }
            #if DEBUG
            // `-cmux-mobile-open-compose`: the menu opens at launch (its captures).
            .task {
                guard CommandLine.arguments.contains("-cmux-mobile-open-compose"), !DebugLaunch.openedCompose else { return }
                DebugLaunch.openedCompose = true
                try? await Task.sleep(for: .milliseconds(600))
                setOpen(true)
                // `-cmux-mobile-compose-cycle`: then it closes and opens again every 2 s (its recordings).
                guard CommandLine.arguments.contains("-cmux-mobile-compose-cycle") else { return }
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(2))
                    setOpen(!open)
                }
            }
            #endif
            .alert("New Workspace Group", isPresented: Binding(get: { newGroupOnMac != nil }, set: { if !$0 { newGroupOnMac = nil } }),
                   presenting: newGroupOnMac) { mac in
                TextField(MacWorkspaceGroup.newGroupName, text: $groupNameText)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .accessibilityIdentifier("workspaces.newGroup.name")
                Button("Cancel", role: .cancel) {}
                Button("Create") { creator.newGroup(on: mac.id, name: groupNameText) }
                    .keyboardShortcut(.defaultAction)
            } message: { mac in
                Text("An empty group on \(sameNames.displayName(mac)). Add workspaces with New Workspace in Group or Move Workspace to Group.")
            }
    }

    /// The circle, or the panel it grows into: one glass shape (`glassEffectID` in one
    /// container), so iOS morphs one into the other. The panel's content grows out of the
    /// button's corner with it and fades in; closing runs the same back into the +.
    @ViewBuilder private func morphing(_ screen: CGSize) -> some View {
        let width = min(WorkspaceCompose.panelWidth, screen.width - 2 * WorkspaceCompose.panelInset)
        GlassEffectContainer {
            if open {
                WorkspaceComposePanel(
                    model: WorkspaceComposeOptions.make(creator: creator, store: store, filter: filter, macText: macText),
                    creator: creator,
                    maxHeight: max(WorkspaceCompose.size * 3, screen.height * 0.8 - WorkspaceCompose.gap),
                    choose: choose
                )
                .frame(width: width)
                .glassEffect(panelGlass, in: .rect(cornerRadius: WorkspaceCompose.radius))
                .glassEffectID("compose", in: namespace)
                .transition(reduceMotion ? .opacity : .scale(scale: 0.12, anchor: .bottomTrailing).combined(with: .opacity))
                .accessibilityAddTraits(.isModal)
                .accessibilityAction(.escape) { setOpen(false) }
            } else {
                WorkspaceComposeButton { setOpen(true) }
                    .glassEffect(.regular.interactive(), in: .circle)
                    .glassEffectID("compose", in: namespace)
                    .transition(reduceMotion ? .opacity : .scale(scale: 0.5, anchor: .bottomTrailing).combined(with: .opacity))
            }
        }
    }

    private var panelGlass: Glass {
        #if DEBUG
        switch UserDefaults.standard.string(forKey: "composeGlass") {
        case "clear": return .clear
        case "clearTint": return .clear.tint(Color(uiColor: .systemBackground).opacity(0.3))
        case "clearTintLight": return .clear.tint(Color(uiColor: .systemBackground).opacity(0.15))
        default: break
        }
        #endif
        return .regular
    }

    private func setOpen(_ value: Bool) {
        guard value != open else { return }
        if value { theme.haptics.selection() }
        withAnimation(morph) { open = value }
    }

    /// A row was chosen: the panel folds back, then the choice runs.
    private func choose(_ choice: WorkspaceComposeChoice) {
        setOpen(false)
        switch choice {
        case let .create(start, directory, macID):
            begin(start, directory: directory, macID: macID)
        case let .newGroup(mac):
            groupNameText = ""
            newGroupOnMac = mac
        case let .browse(mac, name):
            creator.folders.browse(macID: mac.id, macName: name)
        }
    }

    /// Creates a workspace and hands it to the tab to open; the row is optimistic until the Mac confirms.
    private func begin(_ start: NewWorkspaceStart, directory: String?, macID: String?) {
        guard let workspace = creator.create(start: start, directory: directory, macID: macID, placement: nil) else {
            theme.haptics.warning()
            return
        }
        theme.haptics.impactLight()
        started([workspace])
    }
}

/// One group of compose rows, named so the list keeps its rows' identity as groups come and go.
struct ComposeGroup: Identifiable {
    let id: String
    let view: AnyView
}

/// A folder path in a compose submenu, its path its identity.
struct ComposeFolder: Identifiable {
    let path: String
    var id: String { path }
}

/// An agent harness in the Agent submenu, its name its identity.
struct ComposeHarness: Identifiable {
    let name: String
    var id: String { name }
}

/// What a row of the compose menu asks for.
enum WorkspaceComposeChoice {
    case create(NewWorkspaceStart, String?, String?)
    case newGroup(MacDevice)
    case browse(MacDevice, String)
}

/// The open compose menu, Slack's layout: rows of an icon tile, a bold title and a line under it,
/// in groups split by full-width hairlines, over New Workspace, a full-width capsule at the bottom
/// where the + was. The rows nearest the thumb are the ones used most (start something), the Mac
/// and organizing rows farthest. Folder lists and the Mac choice are system menus from their row.
/// Taller than the screen allows (large text, many rows): the rows scroll, the capsule stays.
struct WorkspaceComposePanel: View {
    let model: WorkspaceComposeOptions
    let creator: WorkspaceCreator
    let maxHeight: CGFloat
    let choose: (WorkspaceComposeChoice) -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    func displayName(_ mac: MacDevice) -> String { model.sameNames.displayName(mac) }

    var body: some View {
        // Room for every row: the rows over New Workspace. Taller than the screen allows: the rows
        // scroll under New Workspace, whose bar lets the system's soft scroll edge fade them out
        // where they meet it (`safeAreaBar`), as under a navigation bar or the tab bar.
        ViewThatFits(in: .vertical) {
            VStack(spacing: 0) {
                rows
                primaryBar
            }
            ScrollView { rows }
                .scrollBounceBehavior(.basedOnSize)
                .scrollEdgeEffectStyle(.soft, for: .all)
                .safeAreaBar(edge: .bottom, spacing: 0) { primaryBar }
        }
        .frame(maxHeight: maxHeight)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("workspaces.compose.menu")
    }

    private var primaryBar: some View {
        primary
            .padding(.horizontal, 12)
            .padding(.top, 6)
            .padding(.bottom, 12)
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 0) {
            let groups = self.groups
            ForEach(groups) { group in
                if group.id != groups.first?.id {
                    Rectangle()
                        .fill(theme.colors.separator.color)
                        .frame(height: 1 / 3)
                        .padding(.vertical, 6)
                        .accessibilityHidden(true)
                }
                group.view
            }
        }
        .padding(.top, groups.isEmpty ? 0 : 10)
    }

    /// The groups over New Workspace, top to bottom (the farthest from the thumb first).
    private var groups: [ComposeGroup] {
        guard let mac = model.target, let options = model.options else { return [] }
        let name = displayName(mac)
        var groups: [ComposeGroup] = []
        // Where a new workspace goes, and organizing.
        let showsMac = model.showsMacPicker && model.macs.count > 1
        if showsMac || model.canNewGroup {
            groups.append(ComposeGroup(id: "mac", view: AnyView(VStack(spacing: 0) {
                if showsMac { macRow(mac) }
                if model.canNewGroup {
                    row("New Workspace Group", "An empty group to fill", symbol: "rectangle.stack.badge.plus",
                        id: "workspaces.newGroup") { choose(.newGroup(mac)) }
                }
            })))
        }
        // Open a place: a recent folder, or any folder on the Mac (the browser also takes a typed path).
        if !model.recents.isEmpty || model.browsesFolders {
            groups.append(ComposeGroup(id: "places", view: AnyView(VStack(spacing: 0) {
                if !model.recents.isEmpty { openRecent }
                if model.browsesFolders {
                    // Any folder cmux can open on the Mac, after the person's Allow (MacFolderBrowsing).
                    row("Browse Folders", "Pick any folder on \(name)", symbol: "folder", id: "workspaces.browseFolders") {
                        choose(.browse(mac, name))
                    }
                }
            })))
        }
        // Start something new: an agent chat, an agent, a browser, a terminal.
        groups.append(ComposeGroup(id: "start", view: AnyView(VStack(spacing: 0) {
            newAgentChat
            agentWorkspace(options)
            if options.browser {
                row("Browser", "A web page in its own workspace", symbol: "globe", id: "workspaces.newBrowser") {
                    choose(.create(.browser, nil, mac.id))
                }
            }
            row("Terminal", "A shell on \(name)", symbol: "apple.terminal", id: "workspaces.newTerminal") {
                choose(.create(.terminal, nil, mac.id))
            }
        })))
        return groups
    }

    /// New Workspace: the full-width capsule at the panel's bottom (Slack's Message). With no Mac
    /// to start on, the panel says why instead.
    @ViewBuilder private var primary: some View {
        if let mac = model.target {
            let tap = model.tap ?? creator.tapStart(on: mac.id)
            // The system's default-action look, as an alert's Create: the filled system tint with
            // white ink, not the shell's black-and-white tint (Aziz, 2026-12-08).
            Button {
                choose(.create(tap.start, tap.directory, mac.id))
            } label: {
                Label("New Workspace", systemImage: "square.and.pencil")
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 36)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.large)
            .tint(Color(uiColor: .systemBlue))
            .accessibilityIdentifier("workspaces.compose.newWorkspace")
            .accessibilityHint(tap.opensAgentChat
                               ? "Creates a workspace with an agent chat in \(Self.folderName(tap.directory ?? "")) on \(displayName(mac))"
                               : "Creates a workspace with a terminal on \(displayName(mac))")
        } else {
            HStack(spacing: 14) {
                tile("desktopcomputer")
                VStack(alignment: .leading, spacing: 2) {
                    Text("No Mac can start a workspace").font(.body.weight(.semibold))
                    Text("Open cmux on your Mac to start one here.")
                        .font(theme.type.rowSubtitle)
                        .foregroundStyle(theme.colors.label2.color)
                }
                Spacer(minLength: 0)
            }
            .foregroundStyle(theme.colors.label.color)
            .padding(.horizontal, 4)
            .padding(.vertical, 8)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("workspaces.compose.noMac")
        }
    }

    private func row(_ title: String, _ detail: String, symbol: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            rowLabel(title, detail, symbol: symbol)
        }
        .buttonStyle(.cmuxPressFill)
        .accessibilityIdentifier(id)
    }

    /// Slack's row: a rounded tile with the symbol, the title in bold and its line under it.
    private func rowLabel(_ title: String, _ detail: String, symbol: String, chevron: Bool = false) -> some View {
        rowLabel(title, detail, chevron: chevron) { tile(symbol) }
    }

    private func rowLabel(_ title: String, _ detail: String, chevron: Bool = false,
                          @ViewBuilder tile: () -> some View) -> some View {
        HStack(spacing: 14) {
            tile()
            VStack(alignment: .leading, spacing: 2) {
                // One line each, as Slack's; at Accessibility sizes two, so a title still reads whole.
                Text(title).font(.body.weight(.semibold)).lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                Text(detail)
                    .font(theme.type.rowSubtitle)
                    .foregroundStyle(theme.colors.label2.color)
                    .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
            }
            Spacer(minLength: 8)
            if chevron {
                Image(systemName: "chevron.up.chevron.down")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(theme.colors.label3.color)
                    .accessibilityHidden(true)
            }
        }
        .foregroundStyle(theme.colors.label.color)
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(.rect)
    }

    private func tile(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 17, weight: .medium))
            .frame(width: 36, height: 36)
            .background(theme.colors.fillSelected.color, in: .rect(cornerRadius: 10))
            .accessibilityHidden(true)
    }

    /// The Mac row: where New Workspace and the rows above it create (`WorkspaceCreator.prefer`).
    private func macRow(_ mac: MacDevice) -> some View {
        Menu {
            Picker(selection: Binding(get: { mac.id }, set: { creator.prefer(macID: $0) })) {
                ForEach(model.macs) { Text(displayName($0)).tag($0.id) }
            } label: {
                Text("Mac")
            }
            .pickerStyle(.inline)
        } label: {
            rowLabel(displayName(mac), "Where new workspaces start", symbol: "desktopcomputer", chevron: true)
        }
        .buttonStyle(.cmuxPressFill)
        .accessibilityIdentifier("workspaces.compose.mac")
        .accessibilityValue(displayName(mac))
    }

    /// Agent ▸: the Mac's agents, each in a terminal workspace of its own. Its tile is the agents
    /// themselves, their own marks overlapping as Slack stacks avatars (Aziz, 2026-12-07: not the
    /// sparkle every app uses for AI), and the submenu lists each by its mark.
    @ViewBuilder private func agentWorkspace(_ options: WorkspaceCreationOptions) -> some View {
        let harnesses = options.agents.filter { !$0.isEmpty }
        if harnesses.count == 1, let harness = harnesses.first {
            Button {
                choose(.create(.agent(harness), nil, model.target?.id))
            } label: {
                rowLabel(Self.agentName(harness), "\(Self.agentName(harness)) in its own terminal") {
                    ComposeAgentTile(harnesses: [harness])
                }
            }
            .buttonStyle(.cmuxPressFill)
            .accessibilityIdentifier("workspaces.newAgentWorkspace.\(harness)")
        } else if harnesses.count > 1 {
            Menu {
                ForEach(harnesses.map(ComposeHarness.init)) { item in
                    let harness = item.name
                    Button {
                        choose(.create(.agent(harness), nil, model.target?.id))
                    } label: {
                        Label {
                            Text(Self.agentName(harness))
                        } icon: {
                            ComposeAgentMenuIcon(harness: harness)
                        }
                    }
                    .accessibilityIdentifier("workspaces.newAgentWorkspace.\(harness)")
                }
            } label: {
                rowLabel("Agent", harnesses.map(Self.agentName).joined(separator: ", ") + " in a terminal", chevron: true) {
                    ComposeAgentTile(harnesses: harnesses)
                }
            }
            .buttonStyle(.cmuxPressFill)
            .accessibilityIdentifier("workspaces.newAgentWorkspace")
        }
    }

    /// Agent Chat ▸: a workspace whose only tab is the agent chat, in one of the Mac's workspace
    /// folders; acpmux on that Mac starts the chat there (`session/new {cwd}`). One Mac lists its
    /// folders; several list each Mac (the target first), then its folders.
    @ViewBuilder private var newAgentChat: some View {
        let destinations = Self.ordered(model.agentDestinations, first: model.target?.id)
        if destinations.count == 1, let only = destinations.first {
            Menu {
                agentFolders(only, idPrefix: "workspaces.newAgentChat")
            } label: {
                rowLabel("Agent Chat", "Chat with an agent in a project", symbol: "bubble.left.and.bubble.right", chevron: true)
            }
            .buttonStyle(.cmuxPressFill)
            .accessibilityIdentifier("workspaces.newAgentChatOn")
        } else if destinations.count > 1 {
            Menu {
                ForEach(destinations) { destination in
                    Menu {
                        agentFolders(destination, idPrefix: "workspaces.newAgentChatOn.\(destination.mac.id)")
                    } label: {
                        Label(displayName(destination.mac), systemImage: "desktopcomputer")
                    }
                    .accessibilityIdentifier("workspaces.newAgentChatOn.\(destination.mac.id)")
                }
            } label: {
                rowLabel("Agent Chat", "Chat with an agent in a project", symbol: "bubble.left.and.bubble.right", chevron: true)
            }
            .buttonStyle(.cmuxPressFill)
            .accessibilityIdentifier("workspaces.newAgentChatOn")
        }
    }

    @ViewBuilder private func agentFolders(_ destination: NewAgentChatDestination, idPrefix: String) -> some View {
        ForEach(destination.folders.map(ComposeFolder.init)) { folder in
            let directory = folder.path
            Button {
                choose(.create(.agent(""), directory, destination.mac.id))
            } label: {
                Label {
                    Text(Self.folderName(directory))
                    Text(directory)
                } icon: {
                    Image(systemName: "folder")
                }
            }
            .accessibilityIdentifier("\(idPrefix).\(Self.folderName(directory))")
        }
    }

    /// Open Recent ▸: the target Mac's workspace folders, each opened as a terminal workspace
    /// there (`cd`), as the Mac's File ▸ Open Recent.
    private var openRecent: some View {
        Menu {
            ForEach(model.recents.map(ComposeFolder.init)) { folder in
                let directory = folder.path
                Button {
                    choose(.create(.terminal, directory, model.target?.id))
                } label: {
                    Label {
                        Text(Self.folderName(directory))
                        Text(directory)
                    } icon: {
                        Image(systemName: "folder")
                    }
                }
                .accessibilityIdentifier("workspaces.recent.\(Self.folderName(directory))")
            }
        } label: {
            rowLabel("Open Recent", "A folder you worked in", symbol: "clock.arrow.circlepath", chevron: true)
        }
        .buttonStyle(.cmuxPressFill)
        .accessibilityIdentifier("workspaces.openRecent")
    }

    /// `destinations` with the Mac `first` (the one New Workspace creates on) at the top, the rest in order.
    static func ordered(_ destinations: [NewAgentChatDestination], first: String?) -> [NewAgentChatDestination] {
        guard let first, let index = destinations.firstIndex(where: { $0.mac.id == first }), index > 0 else { return destinations }
        var ordered = destinations
        ordered.insert(ordered.remove(at: index), at: 0)
        return ordered
    }

    static func agentName(_ harness: String) -> String {
        switch harness {
        case "claude": "Claude"
        case "codex": "Codex"
        default: harness.prefix(1).uppercased() + harness.dropFirst()
        }
    }

    static func folderName(_ directory: String) -> String {
        directory == "~" ? "Home" : (directory as NSString).lastPathComponent
    }
}


/// The Agent row's tile: the Mac's agents as their own marks (`AgentAvatar`, the circles the Feed
/// and the chat draw), the first up and to the leading side, the next overlapping it down and to
/// the trailing side with a ring of the panel cut around it, as Slack stacks avatars. One agent is
/// one larger mark. More than two show the first two.
struct ComposeAgentTile: View {
    let harnesses: [String]

    var body: some View {
        let shown = Array(harnesses.prefix(2))
        ZStack {
            if shown.count == 1, let only = shown.first {
                AgentAvatar(harness: only, side: 30)
            } else {
                if let first = shown.first {
                    AgentAvatar(harness: first, side: 24)
                        .offset(x: -6, y: -6)
                }
                if shown.count > 1 {
                    AgentAvatar(harness: shown[1], side: 24)
                        // The ring: the second mark reads as in front of the first.
                        .padding(1.5)
                        .background(theme.colors.surface.color, in: .circle)
                        .offset(x: 6, y: 6)
                }
            }
        }
        .frame(width: 36, height: 36)
        .accessibilityHidden(true)
    }
}

/// One agent's mark for a system menu item, which draws only an image: its avatar's glyph for
/// this appearance (`AgentAvatarMark.rendered`), else its fallback symbol.
struct ComposeAgentMenuIcon: View {
    let harness: String
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var scale

    var body: some View {
        let rendered = AgentAvatarMark.rendered(harness: harness, side: 36, scale: scale)
        if rendered.isMark, let glyph = rendered.glyph(dark: colorScheme == .dark) {
            Image(uiImage: glyph)
        } else {
            Image(systemName: AgentAvatarMark.fallbackSymbol(harness))
        }
    }
}

#if DEBUG
/// DEBUG launch arguments that act once per launch.
@MainActor
final class DebugLaunch {
    static var openedCompose = false
}
#endif
#endif
