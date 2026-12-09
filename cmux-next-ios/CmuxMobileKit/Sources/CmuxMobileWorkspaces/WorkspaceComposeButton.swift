#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// New Workspace: the compose button at the bottom trailing corner of Workspaces, above the tab bar,
/// where Slack puts its compose button (Aziz, 2026-12-07: "make the + button at the bottom right the
/// workspace compose button, morphing like Slack's compose button and presenting its options").
///
/// Closed it is a glass circle with a plus. A tap morphs it in place, as Slack's does: the circle
/// stretches into the panel's primary pill (New Workspace, the old toolbar button's plain tap), and a
/// glass panel grows up and to the left out of it with every other way to start (the old toolbar
/// button's long-press menu). A tap outside, an option, or VoiceOver's escape morphs it back.
///
/// It replaces the top-right New Workspace toolbar button and the New Task button that opened the
/// task composer; the composer is gone.
struct WorkspaceComposeButton: View, Equatable {
    let creator: WorkspaceCreator
    /// The Mac a tap creates on: the filtered Mac, else the preferred one. Nil: no Mac can take a
    /// workspace now, so the button shows dimmed and does nothing.
    let target: MacDevice?
    /// The Mac row is offered only under All Macs; with one Mac filtered, the filter menu is where
    /// the Mac changes.
    let showsMacPicker: Bool
    /// The team's same-name Macs, tagged as the filter menu tags them.
    let sameNames: MacNameDisambiguation
    /// The target Mac's recent directories (`WorkspaceCreator.recentDirectories`), from the list.
    let recents: [String]
    /// What the primary pill starts on `target` (`WorkspaceCreator.tapStart`).
    let tap: NewWorkspaceTap?
    /// What the backend offers on `target`, and the Macs it can create on.
    let options: WorkspaceCreationOptions?
    let macs: [MacDevice]
    /// New Workspace Group… (the Mac's File menu row): an empty group on the target Mac.
    let canNewGroup: Bool
    let newGroup: () -> Void
    /// New Agent Chat ▸: the Macs it can start on, each with its folders.
    var agentDestinations: [NewAgentChatDestination] = []
    /// Creates on a named Mac (New Agent Chat ▸ a Mac ▸ a folder).
    var createOn: (NewWorkspaceStart, String?, String) -> Void = { _, _, _ in }
    /// Browse Folders…: the person may see the target Mac's folders, or will be asked to.
    var browsesFolders = false
    let create: (NewWorkspaceStart, String?) -> Void

    /// Its values, not `creator` or the actions.
    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.target == b.target && a.showsMacPicker == b.showsMacPicker && a.sameNames == b.sameNames && a.recents == b.recents
            && a.tap == b.tap && a.options == b.options && a.macs == b.macs && a.canNewGroup == b.canNewGroup
            && a.agentDestinations == b.agentDestinations && a.browsesFolders == b.browsesFolders
    }

    @State private var isOpen = false
    /// The options' natural height at the panel's width, measured: the panel grows to it.
    @State private var optionsHeight: CGFloat = 0
    @State private var openingFolder = false
    @State private var folderText = ""
    @State private var folderRefusal: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Slack's and Material's compose button: 56 pt, above the 44 pt minimum target.
    static let size: CGFloat = 56
    /// Its gap above the tab bar.
    static let gap: CGFloat = 12
    /// What a list under it leaves free below its last row, so that row scrolls clear of it.
    static let room: CGFloat = size + gap
    /// The open panel's primary pill and its inset from the panel's edges; the panel's corners are
    /// concentric with the pill's.
    static let pillHeight: CGFloat = 50
    static let pillInset: CGFloat = 8
    static let panelRadius: CGFloat = pillHeight / 2 + pillInset
    /// The panel's widest, on an iPad or an unfolded phone (Slack's is a phone's width there too).
    static let panelMaxWidth: CGFloat = 400

    /// The morph. Measured from Slack's (Aziz's recording, 2026-12-07, at 60 fps): it opens in about
    /// 250 ms with a short settle after, and closes in about 200 ms with none.
    static let openAnimation = Animation.spring(response: 0.42, dampingFraction: 0.84)
    static let closeAnimation = Animation.spring(response: 0.3, dampingFraction: 1)

    func displayName(_ mac: MacDevice) -> String { sameNames.displayName(mac) }

    var body: some View {
        GeometryReader { proxy in
            let panelWidth = min(proxy.size.width - 2 * theme.metrics.sideMargin, Self.panelMaxWidth)
            ZStack(alignment: .bottomTrailing) {
                // A tap outside closes it and goes nowhere else, as in Slack.
                Color.clear
                    .contentShape(.rect)
                    .onTapGesture { setOpen(false) }
                    .allowsHitTesting(isOpen)
                    .accessibilityHidden(true)
                morph(panelWidth: max(panelWidth, Self.size),
                      maxPanelHeight: max(proxy.size.height - Self.gap - 8, Self.size))
                    .padding(.trailing, theme.metrics.sideMargin)
                    .padding(.bottom, Self.gap)
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .bottomTrailing)
        }
        // A keyboard never lifts it into the middle of the screen.
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .onChange(of: target == nil) { _, gone in if gone { setOpen(false) } }
        #if DEBUG
        // The `workspace-new` demo opens, closes and taps it as a person does (`WorkspaceComposeDemo`).
        .onReceive(NotificationCenter.default.publisher(for: WorkspaceComposeDemo.name)) { note in
            switch note.object as? WorkspaceComposeDemo {
            case .open: setOpen(true)
            case .close: setOpen(false)
            case .primary:
                guard isOpen, let mac = target else { return }
                let current = creator.tapStart(on: mac.id)
                run { create(current.start, current.directory) }
            case nil: break
            }
        }
        // `-cmux-mobile-open-compose`: the panel opens 2 s after launch, so a capture or its What's New clip shows the
        // closed button first, then the morph (its captures in every look and size).
        .task(id: target != nil) {
            guard target != nil, CommandLine.arguments.contains("-cmux-mobile-open-compose"), !DebugLaunch.openedCompose else { return }
            DebugLaunch.openedCompose = true
            try? await Task.sleep(for: .seconds(2))
            setOpen(true)
        }
        #endif
        .alert("Open Folder", isPresented: $openingFolder) {
            TextField("~/code/project", text: $folderText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityIdentifier("workspaces.openFolder.path")
            Button("Cancel", role: .cancel) {}
            Button("Open") { openFolder() }
                .disabled(WorkspaceFolderPath(folderText) == nil)
                .keyboardShortcut(.defaultAction)
        } message: {
            Text(target.map { "The new workspace's terminal opens in this folder on \(displayName($0))." } ?? "")
        }
        .alert("Can't open this folder", isPresented: Binding(get: { folderRefusal != nil }, set: { if !$0 { folderRefusal = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(folderRefusal ?? "")
        }
    }

    // MARK: The morph

    /// One glass shape that is the circle closed and the panel open. Its options sit at their full
    /// size behind a clip that grows with it, and come in from small and blurred, so they seem to
    /// grow out of the button; the pill on top is the circle stretched.
    private func morph(panelWidth: CGFloat, maxPanelHeight: CGFloat) -> some View {
        let open = isOpen
        let optionsRoom = max(maxPanelHeight - Self.pillHeight - 2 * Self.pillInset, 0)
        let shownOptionsHeight = min(optionsHeight, optionsRoom)
        let panelHeight = shownOptionsHeight + Self.pillHeight + 2 * Self.pillInset
        let shape = RoundedRectangle(cornerRadius: open ? Self.panelRadius : Self.size / 2, style: .continuous)
        return ZStack(alignment: .bottomTrailing) {
            optionsList(scrolls: optionsHeight > optionsRoom, height: shownOptionsHeight)
                .frame(width: panelWidth)
                .padding(.bottom, Self.pillHeight + 2 * Self.pillInset)
                .frame(width: panelWidth, height: panelHeight, alignment: .bottom)
                .scaleEffect(open ? 1 : 0.4, anchor: .bottomTrailing)
                .blur(radius: open ? 0 : 10)
                .opacity(open ? 1 : 0)
                .allowsHitTesting(open)
                .accessibilityHidden(!open)
            pill(panelWidth: panelWidth)
                .padding(open ? Self.pillInset : 0)
        }
        .frame(width: open ? panelWidth : Self.size, height: open ? panelHeight : Self.size, alignment: .bottomTrailing)
        .clipShape(shape)
        .glassEffect(.regular.interactive(!open), in: shape)
        .shadow(color: .black.opacity(open ? 0.18 : 0), radius: 24, y: 8)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(open ? .isModal : [])
        .accessibilityAction(.escape) { setOpen(false) }
    }

    /// Closed: the plus on clear glass, the whole button. Open: New Workspace, in the accent.
    private func pill(panelWidth: CGFloat) -> some View {
        let open = isOpen
        return Button {
            if open {
                guard let mac = target else { return }
                let current = creator.tapStart(on: mac.id)
                run { create(current.start, current.directory) }
            } else {
                guard target != nil else { return }
                theme.haptics.impactLight()
                setOpen(true)
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: open ? "square.and.pencil" : "plus")
                    .font(open ? .body.weight(.semibold) : .title2.weight(.medium))
                    .contentTransition(.symbolEffect(.replace.downUp))
                if open {
                    Text("New Workspace")
                        .font(.body.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .transition(.opacity.combined(with: .scale(scale: 0.85, anchor: .leading)))
                }
            }
            .foregroundStyle(open ? theme.colors.onAccent.color : theme.colors.label.color)
            .frame(width: open ? panelWidth - 2 * Self.pillInset : Self.size,
                   height: open ? Self.pillHeight : Self.size)
            .background {
                Capsule(style: .continuous)
                    .fill(theme.colors.accent.color)
                    .opacity(open ? 1 : 0)
            }
            .contentShape(.capsule)
        }
        .buttonStyle(ComposePressStyle())
        .disabled(target == nil)
        .opacity(target == nil ? 0.45 : 1)
        .accessibilityLabel("New Workspace")
        .accessibilityHint(pillHint)
        .accessibilityIdentifier(open ? "workspaces.new.primary" : "workspaces.new")
    }

    private var pillHint: String {
        guard let mac = target else { return "No Mac can take a new workspace now" }
        guard isOpen else { return "Shows the ways to start a workspace" }
        return tap?.opensAgentChat == true
            ? "Creates a workspace with an agent chat in \(Self.folderName(tap?.directory ?? "")) on \(displayName(mac))"
            : "Creates a workspace with a terminal on \(displayName(mac))"
    }

    /// The options at their natural height, measured so the panel grows to it; past the room above
    /// the button (a short screen, Accessibility sizes) they scroll.
    @ViewBuilder private func optionsList(scrolls: Bool, height: CGFloat) -> some View {
        let options = optionsStack
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { optionsHeight = $0 }
        if scrolls {
            ScrollView { options }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: height)
        } else {
            options
        }
    }

    // MARK: The options

    /// The old toolbar button's long-press menu, as Slack's rows: an icon, a title and what it
    /// does, in short groups.
    private var optionsStack: some View {
        VStack(spacing: 0) {
            if let mac = target, let options {
                // 1. Start something new: an agent chat, a terminal, an agent, a browser.
                newAgentChat
                ComposeOptionButton(symbol: "apple.terminal", title: "New Terminal Workspace",
                                    detail: "A shell on \(displayName(mac))") { run { create(.terminal, nil) } }
                    .accessibilityIdentifier("workspaces.newTerminal")
                newAgentWorkspace(options)
                if options.browser {
                    ComposeOptionButton(symbol: "globe", title: "New Browser Workspace",
                                        detail: "A web page on \(displayName(mac))") { run { create(.browser, nil) } }
                        .accessibilityIdentifier("workspaces.newBrowser")
                }
                // 2. Open a place: a recent folder, the Mac's folders, or a typed path.
                if !recents.isEmpty || options.directories {
                    ComposeOptionDivider()
                    if !recents.isEmpty { openRecent }
                    if browsesFolders {
                        // Any folder cmux can open on the Mac, after the person's Allow (MacFolderBrowsing).
                        ComposeOptionButton(symbol: "folder", title: "Browse Folders…",
                                            detail: "Any folder on \(displayName(mac))") {
                            run { creator.folders.browse(macID: mac.id, macName: displayName(mac)) }
                        }
                        .accessibilityIdentifier("workspaces.browseFolders")
                    }
                    if options.directories {
                        // The Mac's Open Folder… (⌘O): a typed path.
                        ComposeOptionButton(symbol: "folder.badge.plus", title: "Open Folder…", detail: "Type a path") {
                            run {
                                folderText = ""
                                openingFolder = true
                            }
                        }
                        .accessibilityIdentifier("workspaces.openFolder")
                    }
                }
                // 3. Organize, and where New Workspace creates.
                let picksMac = showsMacPicker && macs.count > 1
                if canNewGroup || picksMac { ComposeOptionDivider() }
                if canNewGroup {
                    ComposeOptionButton(symbol: "rectangle.stack.badge.plus", title: "New Workspace Group…",
                                        detail: "Keep workspaces together") { run(newGroup) }
                        .accessibilityIdentifier("workspaces.newGroup")
                }
                if picksMac { macPicker(mac) }
            }
        }
        .padding(.top, Self.pillInset)
    }

    /// New Agent Chat ▸: a workspace whose only tab is the agent chat, in one of the Mac's workspace
    /// folders; acpmux on that Mac starts the chat there (`session/new {cwd}`). One Mac lists its
    /// folders; several list each Mac (the target first), then its folders.
    @ViewBuilder private var newAgentChat: some View {
        let destinations = Self.ordered(agentDestinations, first: target?.id)
        if destinations.count == 1, let only = destinations.first {
            Menu {
                agentFolders(only, idPrefix: "workspaces.newAgentChat")
            } label: {
                ComposeOptionLabel(symbol: "bubble.left.and.bubble.right", title: "New Agent Chat",
                                   detail: "In a folder on \(displayName(only.mac))", opensMenu: true)
            }
            .menuStyle(.button)
            .buttonStyle(ComposeOptionStyle())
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
                ComposeOptionLabel(symbol: "bubble.left.and.bubble.right", title: "New Agent Chat",
                                   detail: "In a folder on one of your Macs", opensMenu: true)
            }
            .menuStyle(.button)
            .buttonStyle(ComposeOptionStyle())
            .accessibilityIdentifier("workspaces.newAgentChatOn")
        }
    }

    @ViewBuilder private func agentFolders(_ destination: NewAgentChatDestination, idPrefix: String) -> some View {
        ForEach(destination.folders, id: \.self) { directory in
            Button {
                run { createOn(.agent(""), directory, destination.mac.id) }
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

    /// New Claude Workspace, or New Agent Workspace ▸ each agent the Mac has.
    @ViewBuilder private func newAgentWorkspace(_ options: WorkspaceCreationOptions) -> some View {
        let harnesses = options.agents.filter { !$0.isEmpty }
        if harnesses.count == 1, let harness = harnesses.first {
            ComposeOptionButton(symbol: "sparkle", title: "New \(Self.agentName(harness)) Workspace",
                                detail: "\(Self.agentName(harness)) in a terminal") { run { create(.agent(harness), nil) } }
                .accessibilityIdentifier("workspaces.newAgentWorkspace.\(harness)")
        } else if harnesses.count > 1 {
            Menu {
                ForEach(harnesses, id: \.self) { harness in
                    Button(Self.agentName(harness), systemImage: "sparkle") { run { create(.agent(harness), nil) } }
                        .accessibilityIdentifier("workspaces.newAgentWorkspace.\(harness)")
                }
            } label: {
                ComposeOptionLabel(symbol: "sparkle", title: "New Agent Workspace",
                                   detail: harnesses.map(Self.agentName).formatted(.list(type: .or)), opensMenu: true)
            }
            .menuStyle(.button)
            .buttonStyle(ComposeOptionStyle())
            .accessibilityIdentifier("workspaces.newAgentWorkspace")
        }
    }

    /// Open Recent ▸: the target Mac's workspace folders, each opened as a terminal workspace there
    /// (`cd`), as the Mac's File ▸ Open Recent.
    private var openRecent: some View {
        Menu {
            ForEach(recents, id: \.self) { directory in
                Button {
                    run { create(.terminal, directory) }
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
            ComposeOptionLabel(symbol: "clock.arrow.circlepath", title: "Open Recent",
                               detail: recents.prefix(3).map(Self.folderName).joined(separator: ", "), opensMenu: true)
        }
        .menuStyle(.button)
        .buttonStyle(ComposeOptionStyle())
        .accessibilityIdentifier("workspaces.openRecent")
    }

    /// Where New Workspace creates, under All Macs with several Macs.
    private func macPicker(_ mac: MacDevice) -> some View {
        Menu {
            Picker(selection: Binding(get: { mac.id }, set: { creator.prefer(macID: $0) })) {
                ForEach(macs) { Text(displayName($0)).tag($0.id) }
            } label: {
                Label("Mac", systemImage: "desktopcomputer")
            }
            .pickerStyle(.inline)
        } label: {
            ComposeOptionLabel(symbol: "desktopcomputer", title: "Mac", detail: displayName(mac), opensMenu: true)
        }
        .menuStyle(.button)
        .buttonStyle(ComposeOptionStyle())
        .accessibilityIdentifier("workspaces.compose.mac")
    }

    // MARK: Actions

    private func setOpen(_ open: Bool) {
        guard isOpen != open else { return }
        withAnimation((open ? Self.openAnimation : Self.closeAnimation).unlessReduceMotion) { isOpen = open }
    }

    /// An option: the panel morphs back into the button as the option runs.
    private func run(_ action: @escaping () -> Void) {
        setOpen(false)
        action()
    }

    private func openFolder() {
        guard let folder = WorkspaceFolderPath(folderText), let mac = target else { return }
        if let refusal = folder.refusal(macName: displayName(mac)) {
            folderRefusal = refusal
            return
        }
        create(.terminal, folder.path)
    }

    /// `destinations` with the Mac `first` (the one a tap creates on) at the top, the rest in order.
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

/// The button's press: it gives a little under the finger, as Slack's does before it opens.
private struct ComposePressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .animation(theme.motion.press.unlessReduceMotion, value: configuration.isPressed)
    }
}

/// One of the panel's options: Slack's row, an icon tile, a title and a line on what it does.
private struct ComposeOptionButton: View {
    let symbol: String
    let title: String
    let detail: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ComposeOptionLabel(symbol: symbol, title: title, detail: detail, opensMenu: false)
        }
        .buttonStyle(ComposeOptionStyle())
    }
}

private struct ComposeOptionLabel: View {
    let symbol: String
    let title: String
    let detail: String
    /// The row opens a menu of choices (folders, agents, Macs).
    let opensMenu: Bool
    @ScaledMetric(relativeTo: .body) private var tile: CGFloat = 32

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(theme.colors.label.color)
                .frame(width: tile, height: tile)
                .background(theme.colors.fill.color, in: .rect(cornerRadius: 9, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(theme.colors.separator.color.opacity(0.6), lineWidth: 0.5)
                }
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(theme.colors.label.color)
                if !detail.isEmpty {
                    Text(detail)
                        .font(.footnote)
                        .foregroundStyle(theme.colors.label2.color)
                }
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            if opensMenu {
                Image(systemName: "chevron.up.chevron.down")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(theme.colors.label3.color)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .contentShape(.rect)
    }
}

/// A row's press: Slack's wash across the row, inset in the panel.
private struct ComposeOptionStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(theme.colors.fillPressed.color)
                    .opacity(configuration.isPressed ? 1 : 0)
                    .padding(.horizontal, 6)
            }
    }
}

/// The line between the panel's groups.
private struct ComposeOptionDivider: View {
    var body: some View {
        Rectangle()
            .fill(theme.colors.separator.color.opacity(0.7))
            .frame(height: 0.5)
            .padding(.horizontal, 14)
            .padding(.vertical, 4)
            .accessibilityHidden(true)
    }
}

#if DEBUG
/// The `workspace-new` demo's hand on the compose button (DemoDriver): open its panel, close it,
/// or tap the panel's New Workspace.
public enum WorkspaceComposeDemo: Sendable {
    case open, close, primary

    static let name = Notification.Name("cmuxMobile.demo.workspaceCompose")

    @MainActor public static func post(_ request: WorkspaceComposeDemo) {
        NotificationCenter.default.post(name: name, object: request)
    }
}
#endif

/// The compose button over the Workspaces list, and the room the list leaves under its last row.
/// The model reads the workspaces (recent folders), so it is its own view: a Mac update re-runs
/// this, not the list's page.
struct WorkspaceComposeHost: View {
    let host: WorkspacesList

    var body: some View { host.composeButton() }
}
#endif
