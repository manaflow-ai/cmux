#if os(iOS)
import CmuxAgentBrands
import CmuxMobileDesign
import CmuxMobileModel
import SwiftUI

private let theme = CmuxMobileTheme.standard
private let newWorkspaceTitle = String(localized: "mobile.workspaces.new", defaultValue: "New Workspace", bundle: .module)

/// New Workspace: the compose button at the bottom trailing corner of Workspaces, above the tab bar,
/// where Slack puts its compose button (Aziz, 2026-12-07: "make the + button at the bottom right the
/// workspace compose button, morphing like Slack's compose button and presenting its options").
///
/// Closed it is a glass circle with a plus. A tap morphs it in place, as Slack's does: the circle
/// stretches into the panel's primary pill (New Workspace, the old toolbar button's plain tap), and a
/// glass panel grows up and to the left out of it with every other way to start (the old toolbar
/// button's long-press menu). A row with choices (folders, agents, Macs) opens in place inside the
/// panel. A tap outside, an option, or VoiceOver's escape morphs it back.
///
/// It replaces the top-right New Workspace toolbar button and the New Task button that opened the
/// task composer; the composer is gone.
struct WorkspaceComposeButton: View, Equatable {
    let creator: WorkspaceCreator
    /// The Mac a tap creates on: the filtered Mac, else the preferred one. Nil: no Mac can take a
    /// workspace now, so the button shows dimmed and a tap on it says why (`unavailable`).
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
    /// A tap while `target` is nil: say why no workspace can be made (the app's toast).
    var unavailable: () -> Void = {}
    let create: (NewWorkspaceStart, String?) -> Void

    /// Its values, not `creator` or the actions.
    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.target == b.target && a.showsMacPicker == b.showsMacPicker && a.sameNames == b.sameNames && a.recents == b.recents
            && a.tap == b.tap && a.options == b.options && a.macs == b.macs && a.canNewGroup == b.canNewGroup
            && a.agentDestinations == b.agentDestinations && a.browsesFolders == b.browsesFolders
    }

    @State private var isOpen = false
    /// The pill's fades (Slack's pill is its color from the first frame, so its words always read).
    @State private var fades = ComposeFades()
    /// The row open in place to its choices (a folder, an agent, a Mac), if any.
    @State private var expanded: ComposeSection?
    /// The options' natural height at the panel's width, measured: the panel grows to it.
    @State private var optionsHeight: CGFloat = 0
    /// The rows exist only while the panel is open or closing. Closed, they were still in the view
    /// tree (transparent, scaled to 0.4 behind the +), and VoiceOver found "New Terminal Workspace"
    /// over the list: inside the glass, neither the container's nor each row's accessibilityHidden
    /// reached them (two fleet runs). Unmounted, there is nothing to find.
    @State private var optionsMounted = false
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
    /// concentric with the pill's. Slack's pill measured about 44 pt (the recording at 1 pt per pixel).
    static let pillHeight: CGFloat = 46
    static let pillInset: CGFloat = 8
    /// The least room between the pill's words and its ends, so large text shrinks before it is cut.
    static let pillTextInset: CGFloat = 16
    static let panelRadius: CGFloat = pillHeight / 2 + pillInset
    /// The panel's widest, on an iPad or an unfolded phone (Slack's is a phone's width there too).
    static let panelMaxWidth: CGFloat = 400
    /// The list left in view above the open panel, so a tap there closes it: a quarter of the room,
    /// never less than 120 pt (Aziz, 2026-12-10: with Open Recent open the panel reached the top
    /// bar and left nothing to tap out on).
    static let tapOutShare: CGFloat = 0.25
    static let tapOutMin: CGFloat = 120

    /// The open panel's tallest in a room `height` high: the room less the gap under it and the
    /// tap-out space above it; past that its options scroll.
    static func maxPanelHeight(in height: CGFloat) -> CGFloat {
        max(height - gap - max(height * tapOutShare, tapOutMin), size)
    }

    /// The morph. Measured from Slack's (Aziz's recording, 2026-12-07, at 60 fps, each frame's distance
    /// to the settled one): it opens 96% of the way in about 200 ms, overshoots a little and settles by
    /// about 370 ms; it closes 96% of the way in about 135 ms, settled by about 270 ms.
    static let openAnimation = Animation.spring(response: 0.32, dampingFraction: 0.8)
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
                      maxPanelHeight: Self.maxPanelHeight(in: proxy.size.height))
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
        .alert(String(localized: "Open Folder", bundle: .module), isPresented: $openingFolder) {
            TextField("~/code/project" as String, text: $folderText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityIdentifier("workspaces.openFolder.path")
            Button(String(localized: "Cancel", bundle: .module), role: .cancel) {}
            Button(String(localized: "Open", bundle: .module)) { openFolder() }
                .disabled(WorkspaceFolderPath(folderText) == nil)
                .keyboardShortcut(.defaultAction)
        } message: {
            Text(target.map { "The new workspace's terminal opens in this folder on \(displayName($0))." } ?? "")
        }
        .alert(String(localized: "Can't Open This Folder", bundle: .module), isPresented: Binding(get: { folderRefusal != nil }, set: { if !$0 { folderRefusal = nil } })) {
            Button(String(localized: "OK", bundle: .module), role: .cancel) {}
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
            Group {
                if optionsMounted {
                    optionsList(scrolls: optionsHeight > optionsRoom, height: shownOptionsHeight)
                } else {
                    Color.clear.frame(height: shownOptionsHeight)
                }
            }
                .frame(width: panelWidth)
                .padding(.bottom, Self.pillHeight + 2 * Self.pillInset)
                .frame(width: panelWidth, height: panelHeight, alignment: .bottom)
                .scaleEffect(open ? 1 : 0.4, anchor: .bottomTrailing)
                .blur(radius: open ? 0 : 10)
                .opacity(open ? 1 : 0)
                .allowsHitTesting(open)
                .accessibilityHidden(!open)
                // Each row hides its own button while closed (ComposePanelOpenKey).
                .environment(\.composePanelOpen, open)
            pill(panelWidth: panelWidth)
                .padding(open ? Self.pillInset : 0)
                // Its own accessibility container, so the pill keeps its own frame: without it, the
                // glass the panel is drawn in gives the pill the whole panel's frame on iOS 27, and
                // VoiceOver's focus and activation land mid-panel, on another option.
                .accessibilityElement(children: .contain)
        }
        .frame(width: open ? panelWidth : Self.size, height: open ? panelHeight : Self.size, alignment: .bottomTrailing)
        .clipShape(shape)
        .glassEffect(.regular.interactive(!open), in: shape)
        // The rows' height, measured outside the glass from a hidden copy (hidden is out of the
        // accessibility tree here), so the first open grows straight to it.
        .background(alignment: .bottomTrailing) {
            optionsStack
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: panelWidth)
                .hidden()
                .allowsHitTesting(false)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    // A row opening in place grows the panel with it; a closed measure lands at once.
                    if isOpen {
                        withAnimation(Self.openAnimation.unlessReduceMotion) { optionsHeight = height }
                    } else {
                        optionsHeight = height
                    }
                }
        }
        // Its touch area is its shape, said outright: on iOS 26.5 the dimmed pill (its opacity below)
        // lost its own, and the tap fell to the workspace row under it.
        .contentShape(shape)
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
                guard target != nil else { return unavailable() }
                theme.haptics.impactLight()
                setOpen(true)
            }
        } label: {
            ComposePillLabel(open: open, fades: fades,
                             room: panelWidth - 2 * Self.pillInset - 2 * Self.pillTextInset)
                .foregroundStyle(fades.filled ? theme.colors.onAccent.color : theme.colors.label.color)
                .frame(width: open ? panelWidth - 2 * Self.pillInset : Self.size,
                       height: open ? Self.pillHeight : Self.size)
                .background {
                    Capsule(style: .continuous)
                        .fill(theme.colors.accent.color)
                        .opacity(fades.filled ? 1 : 0)
                }
                // The words are laid out at full size from the first frame; the growing pill uncovers them.
                .clipShape(.capsule)
                .contentShape(.capsule)
        }
        .buttonStyle(ComposePressStyle())
        // Dimmed with no Mac to take a workspace, never disabled: a disabled button takes no touch,
        // so a tap on it went through to the row under it (Aziz, 2026-12-09: "clicks go to the
        // workspace row underneath it" while the list was dimmed). It takes the tap and says why.
        // Its touch area is the glass shape's (`morph`): on iOS 26.5 this dimmed pill lost its own.
        .opacity(target == nil ? 0.45 : 1)
        .accessibilityLabel(newWorkspaceTitle)
        .accessibilityHint(pillHint)
        .accessibilityIdentifier(open ? "workspaces.new.primary" : "workspaces.new")
    }

    private var pillHint: String {
        guard let mac = target else { return String(localized: "No Mac can take a new workspace now", bundle: .module) }
        guard isOpen else {
            return String(localized: "mobile.workspaces.new.hint", defaultValue: "Shows the ways to start a workspace", bundle: .module)
        }
        return tap?.opensAgentChat == true
            ? PlainCopy.createsAgentChat(in: Self.folderName(tap?.directory ?? ""), on: displayName(mac))
            : PlainCopy.createsTerminal(on: displayName(mac))
    }

    /// The options at their natural height, measured so the panel grows to it; past its tallest (a
    /// row opened in place, a short screen, Accessibility sizes) they scroll, with no indicator (Aziz,
    /// 2026-12-10: "ideally no scroll knob"), and a row that opens scrolls up to show its choices.
    @ViewBuilder private func optionsList(scrolls: Bool, height: CGFloat) -> some View {
        let options = optionsStack
            .fixedSize(horizontal: false, vertical: true)
        if scrolls {
            ScrollViewReader { reader in
                ScrollView { options }
                    .scrollIndicators(.hidden)
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(height: height)
                    .onChange(of: expanded) { _, section in
                        guard let section else { return }
                        withAnimation(Self.openAnimation.unlessReduceMotion) { reader.scrollTo(section, anchor: .top) }
                    }
            }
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
                ComposeOptionButton(symbol: "apple.terminal", title: ComposeText.newTerminal,
                                    detail: ComposeText.newTerminalDetail(displayName(mac))) { run { create(.terminal, nil) } }
                    .accessibilityIdentifier("workspaces.newTerminal")
                newAgentWorkspace(options)
                if options.browser {
                    ComposeOptionButton(symbol: "globe", title: ComposeText.newBrowser,
                                        detail: ComposeText.newBrowserDetail(displayName(mac))) { run { create(.browser, nil) } }
                        .accessibilityIdentifier("workspaces.newBrowser")
                }
                // 2. Open a place: a recent folder, or the Mac's folders (where a typed path goes too).
                if !recents.isEmpty || options.directories {
                    ComposeOptionDivider()
                    if !recents.isEmpty { openRecent }
                    if browsesFolders {
                        // Any folder cmux can open on the Mac, after the person's Allow (MacFolderBrowsing).
                        ComposeOptionButton(symbol: "folder", title: ComposeText.browseFolders,
                                            detail: ComposeText.browseFoldersDetail(displayName(mac))) {
                            run { creator.folders.browse(macID: mac.id, macName: displayName(mac)) }
                        }
                        .accessibilityIdentifier("workspaces.browseFolders")
                    }
                    if options.directories, !browsesFolders {
                        // The Mac's Open Folder… (⌘O), a typed path: only where the Mac's folders can't
                        // be browsed (Don't Allow, an older Mac). Otherwise it is Browse Folders…'s Go to
                        // Folder…, not a row of its own (Aziz, 2026-12-10).
                        ComposeOptionButton(symbol: "folder.badge.plus", title: ComposeText.openFolder, detail: ComposeText.openFolderDetail) {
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
                    ComposeOptionButton(symbol: "rectangle.stack.badge.plus", title: ComposeText.newGroup,
                                        detail: ComposeText.newGroupDetail) { run(newGroup) }
                        .accessibilityIdentifier("workspaces.newGroup")
                }
                if picksMac { macPicker(mac) }
            }
        }
        .padding(.top, Self.pillInset)
    }

    /// New Agent Chat: a workspace whose only tab is the agent chat, in one of the Mac's workspace
    /// folders; acpmux on that Mac starts the chat there (`session/new {cwd}`). The row opens in place
    /// to the folders: one Mac's, or each Mac's under its name (the target first).
    @ViewBuilder private var newAgentChat: some View {
        let destinations = Self.ordered(agentDestinations, first: target?.id)
        if !destinations.isEmpty {
            ComposeDisclosureRow(symbol: "bubble.left.and.bubble.right", title: ComposeText.newAgentChat,
                                 detail: destinations.count == 1 ? ComposeText.newAgentChatDetail(displayName(destinations[0].mac))
                                     : ComposeText.newAgentChatDetailAnyMac,
                                 isExpanded: expanded == .agentChat) { toggle(.agentChat) }
                .accessibilityIdentifier("workspaces.newAgentChatOn")
                .id(ComposeSection.agentChat)
            if expanded == .agentChat {
                VStack(spacing: 0) {
                    if destinations.count == 1, let only = destinations.first {
                        agentFolders(only, idPrefix: "workspaces.newAgentChat")
                    } else {
                        ForEach(destinations) { destination in
                            ComposeChildHeader(title: displayName(destination.mac))
                                .accessibilityIdentifier("workspaces.newAgentChatOn.\(destination.mac.id)")
                            agentFolders(destination, idPrefix: "workspaces.newAgentChatOn.\(destination.mac.id)")
                        }
                    }
                }
                .transition(Self.expandTransition)
            }
        }
    }

    @ViewBuilder private func agentFolders(_ destination: NewAgentChatDestination, idPrefix: String) -> some View {
        ForEach(destination.folders, id: \.self) { directory in
            ComposeChildButton(symbol: "folder", title: Self.folderName(directory), detail: directory) {
                run { createOn(.agent(""), directory, destination.mac.id) }
            }
            .accessibilityIdentifier("\(idPrefix).\(Self.folderName(directory))")
        }
    }

    /// New Claude Workspace, or New Agent Workspace opening in place to each agent the Mac has.
    @ViewBuilder private func newAgentWorkspace(_ options: WorkspaceCreationOptions) -> some View {
        let harnesses = options.agents.filter { !$0.isEmpty }
        if harnesses.count == 1, let harness = harnesses.first {
            ComposeOptionButton(symbol: CmuxSymbol.agent, title: ComposeText.newAgentWorkspace(Self.agentName(harness)),
                                detail: ComposeText.agentInTerminal(Self.agentName(harness)), agent: harness) { run { create(.agent(harness), nil) } }
                .accessibilityIdentifier("workspaces.newAgentWorkspace.\(harness)")
        } else if harnesses.count > 1 {
            ComposeDisclosureRow(symbol: CmuxSymbol.agent, title: ComposeText.newAgentWorkspaceAny,
                                 detail: harnesses.map(Self.agentName).formatted(.list(type: .or)),
                                 isExpanded: expanded == .agentWorkspace) { toggle(.agentWorkspace) }
                .accessibilityIdentifier("workspaces.newAgentWorkspace")
                .id(ComposeSection.agentWorkspace)
            if expanded == .agentWorkspace {
                VStack(spacing: 0) {
                    ForEach(harnesses, id: \.self) { harness in
                        ComposeChildButton(symbol: CmuxSymbol.agent, title: Self.agentName(harness), detail: ComposeText.inTerminal, agent: harness) {
                            run { create(.agent(harness), nil) }
                        }
                        .accessibilityIdentifier("workspaces.newAgentWorkspace.\(harness)")
                    }
                }
                .transition(Self.expandTransition)
            }
        }
    }

    /// Open Recent: the target Mac's workspace folders, opening in place; each opens as a terminal
    /// workspace there (`cd`), as the Mac's File ▸ Open Recent.
    @ViewBuilder private var openRecent: some View {
        ComposeDisclosureRow(symbol: "clock.arrow.circlepath", title: ComposeText.openRecent,
                             detail: recents.prefix(3).map(Self.folderName).joined(separator: ", "),
                             isExpanded: expanded == .recent) { toggle(.recent) }
            .accessibilityIdentifier("workspaces.openRecent")
            .id(ComposeSection.recent)
        if expanded == .recent {
            VStack(spacing: 0) {
                ForEach(recents, id: \.self) { directory in
                    ComposeChildButton(symbol: "folder", title: Self.folderName(directory), detail: directory) {
                        run { create(.terminal, directory) }
                    }
                    .accessibilityIdentifier("workspaces.recent.\(Self.folderName(directory))")
                }
            }
            .transition(Self.expandTransition)
        }
    }

    /// Where New Workspace creates, under All Macs with several Macs: the row opens in place to the
    /// Macs, the chosen one checked. A pick closes the row, not the panel.
    @ViewBuilder private func macPicker(_ mac: MacDevice) -> some View {
        ComposeDisclosureRow(symbol: "desktopcomputer", title: ComposeText.mac, detail: displayName(mac),
                             isExpanded: expanded == .mac) { toggle(.mac) }
            .accessibilityIdentifier("workspaces.compose.mac")
            .id(ComposeSection.mac)
        if expanded == .mac {
            VStack(spacing: 0) {
                ForEach(macs) { candidate in
                    ComposeChildButton(symbol: "desktopcomputer", title: displayName(candidate), detail: "",
                                       checked: candidate.id == mac.id) {
                        theme.haptics.selection()
                        creator.prefer(macID: candidate.id)
                        toggle(.mac)
                    }
                    .accessibilityAddTraits(candidate.id == mac.id ? .isSelected : [])
                    .accessibilityIdentifier("workspaces.compose.mac.\(candidate.id)")
                }
            }
            .transition(Self.expandTransition)
        }
    }

    /// A row's choices come in under it: they fade and drop from the row as the panel grows to them.
    private static let expandTransition = AnyTransition.opacity.combined(with: .offset(y: -8))

    private func toggle(_ section: ComposeSection) {
        withAnimation(Self.openAnimation.unlessReduceMotion) { expanded = expanded == section ? nil : section }
    }

    // MARK: Actions

    private func setOpen(_ open: Bool) {
        guard isOpen != open else { return }
        // The fades first, each in its own transaction; the morph last.
        withAnimation(ComposeFades.fill(open).unlessReduceMotion) { fades.filled = open }
        withAnimation(ComposeFades.words(open).unlessReduceMotion) { fades.words = open }
        withAnimation(ComposeFades.swap(open).unlessReduceMotion) { fades.swapped = open }
        if open { optionsMounted = true }
        withAnimation((open ? Self.openAnimation : Self.closeAnimation).unlessReduceMotion) {
            isOpen = open
            if !open { expanded = nil }
        } completion: {
            // Closed for good (not reopened mid-close): the rows leave the tree.
            if !isOpen { optionsMounted = false }
        }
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

/// The pill's icon and words, as Slack's Message pill (Aziz's recording, frames 206 to 232 and 412 to
/// 427 at 60 fps): one group, centered in the pill. Closed, only the + shows, in the circle's middle;
/// the group's shift from there rides the morph's spring, so the + slides left as the pill grows and
/// the words, at full size from the first frame, come in beside it under the pill's clip. The +
/// cross-fades into the compose icon in place about four frames in; the words fade up in about 100 ms.
/// Closing runs the same backwards, quicker, so the shrinking pill is never empty.
///
/// The fades are separate states, each changed in its own transaction (`ComposeFades`); nothing here
/// carries an animation, so where the icon and the words sit only ever moves with the morph's spring.
/// (Animations scoped to their opacity let the words' position wait out the icon fade's delay: they
/// sat still for three frames while the icon moved, measured frame by frame.)
struct ComposePillLabel: View {
    let open: Bool
    let fades: ComposeFades
    /// The widest the words get (the open pill less its end insets); the same open and closed, so the
    /// words keep one layout and width through the morph.
    let room: CGFloat
    @State private var wordsWidth: CGFloat = 0

    static let spacing: CGFloat = 8
    /// Hidden, not gone: a view at opacity 0 leaves the render tree and joins late when it shows again.
    static let hidden: Double = 0.001
    /// Slack's + is 14 pt across with a 2 pt stroke (1 pt per pixel in the recording): SF's plus at
    /// 17 pt semibold. Fixed, because the circle it sits in is.
    static let plusFont = Font.system(size: 17, weight: .semibold)

    var body: some View {
        HStack(spacing: Self.spacing) {
            ZStack {
                Image(systemName: "plus")
                    .font(Self.plusFont)
                    .opacity(fades.swapped ? Self.hidden : 1)
                Image(systemName: "square.and.pencil")
                    .font(.body.weight(.semibold))
                    .opacity(fades.swapped ? 1 : Self.hidden)
            }
            .accessibilityHidden(true)
            Text(newWorkspaceTitle)
                .font(.body.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { wordsWidth = $0 }
                .opacity(fades.words ? 1 : Self.hidden)
        }
        // Closed, the + is the middle: the group moves right by half the words and their gap.
        .offset(x: open ? 0 : (wordsWidth + Self.spacing) / 2)
        .frame(width: max(room, 0))
    }
}

/// The pill's fades, apart from the morph: its accent and label color, the words, and the + turning
/// into the compose icon. Each turns in its own transaction, timed from Slack's frames.
struct ComposeFades: Equatable {
    var filled = false
    var words = false
    var swapped = false

    /// The accent comes in over the first three frames of the open and goes over the last of the close,
    /// when the pill is nearly the circle again.
    static func fill(_ open: Bool) -> Animation {
        open ? .easeOut(duration: 0.05) : .easeInOut(duration: 0.08).delay(0.1)
    }

    /// The words are faintly there one frame in and whole by about 100 ms; closing, they fade evenly
    /// over the first four frames, as Slack's do.
    static func words(_ open: Bool) -> Animation {
        open ? .easeOut(duration: 0.1) : .linear(duration: 0.07)
    }

    /// Slack keeps the + beside the words coming in for three frames, then swaps it in two (frames 211
    /// and 212); closing, it swaps back over frames 3 to 6 of the shrink (frames 416 to 419).
    static func swap(_ open: Bool) -> Animation {
        open ? .easeInOut(duration: 0.05).delay(0.05) : .easeInOut(duration: 0.05).delay(0.06)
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

/// The panel's rows that open in place.
private enum ComposeSection: Hashable {
    case agentChat, agentWorkspace, recent, mac
}

/// One of the panel's options: Slack's row, an icon tile, a title and a line on what it does.
/// Whether the New Workspace panel is open, for its rows: a closed panel's rows (transparent, scaled
/// to 0.4 behind the + button) hide their own buttons from accessibility. Hiding their container did
/// not reach them: the glass panel hosts them apart, and the fleet UI test still found "New Terminal
/// Workspace" over the list with the panel closed.
private struct ComposePanelOpenKey: EnvironmentKey { static let defaultValue = true }

extension EnvironmentValues {
    fileprivate var composePanelOpen: Bool {
        get { self[ComposePanelOpenKey.self] }
        set { self[ComposePanelOpenKey.self] = newValue }
    }
}

private struct ComposeOptionButton: View {
    let symbol: String
    let title: String
    let detail: String
    /// A harness (`claude`, `codex`): the row draws its brand mark instead of `symbol`.
    var agent: String? = nil
    let action: () -> Void
    @Environment(\.composePanelOpen) private var panelOpen

    var body: some View {
        Button(action: action) {
            ComposeOptionLabel(symbol: symbol, title: title, detail: detail, disclosure: nil, agent: agent)
        }
        .buttonStyle(ComposeOptionStyle())
        .accessibilityHidden(!panelOpen)
    }
}

/// A row with choices under it (folders, agents, Macs): a tap opens it in place, inside the panel,
/// instead of a system menu (which on iOS 26 morphs the whole glass panel into the menu).
private struct ComposeDisclosureRow: View {
    let symbol: String
    let title: String
    let detail: String
    let isExpanded: Bool
    let toggle: () -> Void
    @Environment(\.composePanelOpen) private var panelOpen

    var body: some View {
        Button(action: toggle) {
            ComposeOptionLabel(symbol: symbol, title: title, detail: detail, disclosure: isExpanded)
        }
        .buttonStyle(ComposeOptionStyle())
        .accessibilityValue(isExpanded ? ComposeText.expanded : ComposeText.collapsed)
        .accessibilityHint(isExpanded ? ComposeText.hidesChoices : ComposeText.showsChoices)
        .accessibilityHidden(!panelOpen)
    }
}

private struct ComposeOptionLabel: View {
    let symbol: String
    let title: String
    let detail: String
    /// Nil: a plain option. False or true: the row opens in place, and is open.
    let disclosure: Bool?
    /// A harness whose brand mark the tile draws instead of `symbol`.
    var agent: String? = nil
    /// Slack's rows measured at 1 pt per pixel: a 56 pt pitch, a 30 pt icon tile, a 16 pt semibold title.
    @ScaledMetric(relativeTo: .callout) private var tile: CGFloat = 30
    @Environment(\.dynamicTypeSize) private var typeSize
    /// Developer > Switches > New Workspace Icons (`DevSwitch.composeIcons`).
    @AppStorage("devswitch.compose.icons") private var iconSwitch = ""
    /// Developer > Switches > New Workspace Glyphs (`DevSwitch.composeGlyphs`).
    @AppStorage("devswitch.compose.glyphs") private var glyphSwitch = ""

    /// A custom glyph family sits on the soft tile unless New Workspace Icons names a treatment.
    private var style: ComposeIconStyle {
        iconSwitch.isEmpty && ComposeGlyphFamily(glyphSwitch) != .symbols ? .soft : ComposeIconStyle(iconSwitch)
    }

    var body: some View {
        Group {
            // At Accessibility sizes the tile sits on its own line above the words, so the title gets the
            // row's whole width and wraps instead of being squeezed to a word a line.
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        tileView
                        Spacer(minLength: 0)
                        chevron
                    }
                    words.lineLimit(4)
                }
            } else if style == .baseline {
                // The glyph sits on the title's line, not centered between title and subtitle.
                HStack(alignment: .firstTextBaseline, spacing: 14) {
                    tileView
                    words.lineLimit(1)
                    chevron
                }
            } else {
                HStack(spacing: 14) {
                    tileView
                    words.lineLimit(1)
                    chevron
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .contentShape(.rect)
    }

    private var tileView: some View {
        ComposeOptionIcon(symbol: symbol, style: style, family: ComposeGlyphFamily(glyphSwitch), agent: agent, column: tile)
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .font(.callout.weight(.semibold))
                .foregroundStyle(theme.colors.label.color)
            if !detail.isEmpty {
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(theme.colors.label2.color)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var chevron: some View {
        if let open = disclosure {
            Image(systemName: "chevron.down")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(theme.colors.label3.color)
                .rotationEffect(.degrees(open ? 180 : 0))
                .accessibilityHidden(true)
        }
    }
}

/// The New Workspace panel's row icon treatments (Developer > Switches > New Workspace Icons). Every one
/// keeps the same column width, so titles, child rows and the Mac header stay aligned.
enum ComposeIconStyle: String, CaseIterable {
    /// A filled rounded square with a hairline border (today).
    case tile
    /// A: no tile, a regular-weight glyph in the secondary label color, centered in its column.
    case bare
    /// B: a borderless, quieter rounded square with a regular-weight glyph.
    case soft
    /// C: a borderless circular plate.
    case circle
    /// D: no tile, the glyph on the title's baseline, in the title's color.
    case baseline
    /// E: no tile, the symbol's fill variant, hierarchical.
    case filled

    init(_ raw: String) { self = Self(rawValue: raw) ?? .tile }
}

/// A row's icon in one `ComposeIconStyle`.
struct ComposeOptionIcon: View {
    let symbol: String
    let style: ComposeIconStyle
    var family: ComposeGlyphFamily = .symbols
    /// A harness (`claude`, `codex`): its own brand mark, in its colors, instead of `symbol`.
    var agent: String? = nil
    let column: CGFloat
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        icon.accessibilityHidden(true)
    }

    /// The custom glyph family's mark for this row; empty for none. The agent rows keep buddy
    /// (`CmuxSymbol.agent`) in every family: it is the agent's mark everywhere.
    private var parts: [ComposeGlyphPart] {
        guard let role = ComposeGlyphRole(symbol: symbol), role != .agent else { return [] }
        return family.parts(role)
    }

    /// The row's mark: its custom glyph, or the SF Symbol in `font` when it has none.
    @ViewBuilder private func mark(_ font: Font, large: Bool = false) -> some View {
        if let agent, ComposeAgentMark.has(agent) {
            AgentBrandMark(agent: agent, size: (column * (large ? 0.66 : 0.56)).rounded(), style: .brand)
        } else if !parts.isEmpty {
            // On a tile the glyph fills 60% of it, like the symbols; bare it takes more of the column.
            ComposeGlyphView(parts: parts, size: column * (large ? 0.72 : 0.6))
        } else {
            Image(symbol: symbol).font(font).imageScale(large ? .large : .medium)
        }
    }

    @ViewBuilder private var icon: some View {
        switch style {
        case .tile:
            mark(.subheadline.weight(.medium))
                .foregroundStyle(theme.colors.label.color)
                .frame(width: column, height: column)
                .background(theme.colors.fill.color, in: .rect(cornerRadius: 9, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(theme.colors.separator.color.opacity(0.6), lineWidth: 0.5)
                }
        case .bare:
            mark(.body, large: true)
                .foregroundStyle(theme.colors.label2.color)
                .frame(width: column, height: column)
        case .soft:
            mark(.subheadline)
                .foregroundStyle(theme.colors.label.color)
                .frame(width: column, height: column)
                .background(theme.colors.fill.color.opacity(0.7), in: .rect(cornerRadius: 8, style: .continuous))
        case .circle:
            mark(.subheadline)
                .foregroundStyle(theme.colors.label.color)
                .frame(width: column, height: column)
                .background(theme.colors.fill.color, in: .circle)
        case .baseline:
            mark(.callout, large: true)
                .foregroundStyle(theme.colors.label.color)
                // On its own line at Accessibility sizes, it takes the column's height like the others.
                .frame(width: column, height: typeSize.isAccessibilitySize ? column : nil)
        case .filled:
            mark(.body)
                .symbolVariant(.fill)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(theme.colors.label.color)
                .frame(width: column, height: column)
        }
    }
}

/// A choice under an open row: indented to the titles above, no tile, a check on the chosen one.
private struct ComposeChildButton: View {
    let symbol: String
    let title: String
    let detail: String
    /// A harness (`claude`, `codex`): its own brand mark instead of `symbol`.
    var agent: String? = nil
    var checked = false
    let action: () -> Void
    @ScaledMetric(relativeTo: .callout) private var tile: CGFloat = 30
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.composePanelOpen) private var panelOpen

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                // The icon only decorates; at Accessibility sizes its column goes to the words.
                if !typeSize.isAccessibilitySize {
                    Group {
                        if let agent, ComposeAgentMark.has(agent) {
                            AgentBrandMark(agent: agent, size: (tile * 0.53).rounded(), style: .brand)
                        } else {
                            Image(symbol: symbol)
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(theme.colors.label2.color)
                        }
                    }
                    .frame(width: tile)
                    .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 0) {
                    Text(title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(theme.colors.label.color)
                    if !detail.isEmpty {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(theme.colors.label3.color)
                            .truncationMode(.middle)
                    }
                }
                .lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
                .frame(maxWidth: .infinity, alignment: .leading)
                if checked {
                    Image(systemName: "checkmark")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(theme.colors.label.color)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .contentShape(.rect)
        }
        .buttonStyle(ComposeOptionStyle())
        .accessibilityHidden(!panelOpen)
    }
}

/// A Mac's name over its folders, under New Agent Chat with several Macs.
private struct ComposeChildHeader: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(theme.colors.label2.color)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 58)
            .padding(.top, 6)
            .padding(.bottom, 2)
            .accessibilityAddTraits(.isHeader)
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

/// The agent rows' brand marks (Aziz, 2026-12-15: "for claude and codex here we should use the Claude
/// Code and Codex icons"): a harness with a mark draws it; any other keeps buddy.
enum ComposeAgentMark {
    static func has(_ harness: String) -> Bool { AgentBrandCatalog.spec(forAgent: harness, pointSize: 16) != nil }
}

/// The compose panel's words, from the Workspaces catalog. `ComposeOptionLabel` draws a `String`
/// verbatim, so a literal passed to it never reached any catalog and stayed English in every language.
enum ComposeText {
    static var newTerminal: String { String(localized: "mobile.workspaces.compose.newTerminal", defaultValue: "New Terminal Workspace", bundle: .module) }
    static func newTerminalDetail(_ mac: String) -> String { String(localized: "mobile.workspaces.compose.newTerminal.detail \(mac)", bundle: .module) }
    static var newBrowser: String { String(localized: "mobile.workspaces.compose.newBrowser", defaultValue: "New Browser Workspace", bundle: .module) }
    static func newBrowserDetail(_ mac: String) -> String { String(localized: "mobile.workspaces.compose.newBrowser.detail \(mac)", bundle: .module) }
    static var browseFolders: String { String(localized: "mobile.workspaces.compose.browseFolders", defaultValue: "Browse Folders…", bundle: .module) }
    static func browseFoldersDetail(_ mac: String) -> String { String(localized: "mobile.workspaces.compose.browseFolders.detail \(mac)", bundle: .module) }
    static var openFolder: String { String(localized: "mobile.workspaces.compose.openFolder", defaultValue: "Open Folder…", bundle: .module) }
    static var openFolderDetail: String { String(localized: "mobile.workspaces.compose.openFolder.detail", defaultValue: "Type a path", bundle: .module) }
    static var newGroup: String { String(localized: "mobile.workspaces.compose.newGroup", defaultValue: "New Workspace Group…", bundle: .module) }
    static var newGroupDetail: String { String(localized: "mobile.workspaces.compose.newGroup.detail", defaultValue: "Keep workspaces together", bundle: .module) }
    static var newAgentChat: String { String(localized: "mobile.workspaces.compose.newAgentChat", defaultValue: "New Agent Chat", bundle: .module) }
    static func newAgentChatDetail(_ mac: String) -> String { String(localized: "mobile.workspaces.compose.newAgentChat.detail \(mac)", bundle: .module) }
    static var newAgentChatDetailAnyMac: String { String(localized: "mobile.workspaces.compose.newAgentChat.detailAnyMac", defaultValue: "In a folder on one of your Macs", bundle: .module) }
    static func newAgentWorkspace(_ agent: String) -> String { String(localized: "mobile.workspaces.compose.newAgentWorkspace \(agent)", bundle: .module) }
    static func agentInTerminal(_ agent: String) -> String { String(localized: "mobile.workspaces.compose.agentInTerminal \(agent)", bundle: .module) }
    static var newAgentWorkspaceAny: String { String(localized: "mobile.workspaces.compose.newAgentWorkspaceAny", defaultValue: "New Agent Workspace", bundle: .module) }
    static var inTerminal: String { String(localized: "mobile.workspaces.compose.inTerminal", defaultValue: "In a terminal", bundle: .module) }
    static var openRecent: String { String(localized: "mobile.workspaces.compose.openRecent", defaultValue: "Open Recent", bundle: .module) }
    static var mac: String { String(localized: "mobile.workspaces.compose.mac", defaultValue: "Mac", bundle: .module) }
    static var expanded: String { String(localized: "mobile.workspaces.compose.expanded", defaultValue: "Expanded", bundle: .module) }
    static var collapsed: String { String(localized: "mobile.workspaces.compose.collapsed", defaultValue: "Collapsed", bundle: .module) }
    static var hidesChoices: String { String(localized: "mobile.workspaces.compose.hidesChoices", defaultValue: "Hides the choices", bundle: .module) }
    static var showsChoices: String { String(localized: "mobile.workspaces.compose.showsChoices", defaultValue: "Shows the choices", bundle: .module) }
}
#endif
