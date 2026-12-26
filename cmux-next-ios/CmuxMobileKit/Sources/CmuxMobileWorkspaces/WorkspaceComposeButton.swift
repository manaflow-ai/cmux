#if os(iOS)
import CmuxAgentBrands
import CmuxMobileAgentChat
import CmuxMobileDesign
import CmuxMobileSupport
import CmuxMobileModel
import SwiftUI

private let theme = CmuxMobileTheme.standard
private let newWorkspaceTitle = String(localized: "mobile.workspaces.new", defaultValue: "New Workspace", bundle: .module)

/// New Workspace: the compose button at the bottom trailing corner of Workspaces, above the tab bar,
/// where Slack puts its compose button (Aziz, 2026-12-07: "make the + button at the bottom right the
/// workspace compose button, morphing like Slack's compose button and presenting its options").
///
/// Closed it is a glass circle with the system's compose icon (Aziz, 2026-12-21; it was a plus). A tap morphs it in place, as Slack's does: the circle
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
    /// The panel opened (true) or closed (false): the list's `MenuSnapshot` keeps the model still
    /// while it is open (`WorkspaceComposeHost`), and the inline task composer beside it steps aside.
    var presented: (Bool) -> Void = { _ in }
    /// Its size and place: the tab bar's Search button's (`ComposeRowLayout`).
    var row = ComposeRowLayout()
    let create: (NewWorkspaceStart, String?) -> Void

    /// Its values, not `creator` or the actions.
    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.target == b.target && a.showsMacPicker == b.showsMacPicker && a.sameNames == b.sameNames && a.recents == b.recents
            && a.tap == b.tap && a.options == b.options && a.macs == b.macs && a.canNewGroup == b.canNewGroup
            && a.agentDestinations == b.agentDestinations && a.browsesFolders == b.browsesFolders
            && a.row == b.row
    }

    @State private var isOpen = false
    /// The pill's fades (Slack's pill is its color from the first frame, so its words always read).
    @State private var fades = ComposeFades()
    /// The row open in place to its choices (a folder, an agent, a Mac), if any.
    @State private var expanded: ComposeSection?
    /// The options' natural height at the panel's width, measured: the panel grows to it.
    @State private var optionsHeight: CGFloat = 0
    @State private var openingFolder = false
    @State private var folderText = ""
    @State private var folderRefusal: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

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
    static func maxPanelHeight(in height: CGFloat, row: ComposeRowLayout = ComposeRowLayout()) -> CGFloat {
        max(height - row.bottom - max(height * tapOutShare, tapOutMin), row.size)
    }

    /// The morph. Measured from Slack's (Aziz's recording, 2026-12-07, at 60 fps, each frame's distance
    /// to the settled one): it opens 96% of the way in about 200 ms, overshoots a little and settles by
    /// about 370 ms; it closes 96% of the way in about 135 ms, settled by about 270 ms.
    static let openAnimation = Animation.spring(response: 0.32, dampingFraction: 0.8)
    static let closeAnimation = Animation.spring(response: 0.3, dampingFraction: 1)

    func displayName(_ mac: MacDevice) -> String { sameNames.displayName(mac) }

    var body: some View {
        GeometryReader { proxy in
            let panelWidth = min(proxy.size.width - 2 * row.side, Self.panelMaxWidth)
            ZStack(alignment: .bottomTrailing) {
                // A tap outside closes it and goes nowhere else, as in Slack.
                Color.clear
                    .contentShape(.rect)
                    .onTapGesture { setOpen(false) }
                    .allowsHitTesting(isOpen)
                    .accessibilityHidden(true)
                morph(panelWidth: max(panelWidth, row.size),
                      maxPanelHeight: Self.maxPanelHeight(in: proxy.size.height, row: row))
                    .padding(.trailing, row.side)
                    .padding(.bottom, row.bottom)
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
            case .toggleRecent: toggle(.recent)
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
        let shape = RoundedRectangle(cornerRadius: open ? Self.panelRadius : row.size / 2, style: .continuous)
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
                // Its own accessibility container, so the pill keeps its own frame: without it, the
                // glass the panel is drawn in gives the pill the whole panel's frame on iOS 27, and
                // VoiceOver's focus and activation land mid-panel, on another option.
                .accessibilityElement(children: .contain)
        }
        .frame(width: open ? panelWidth : row.size, height: open ? panelHeight : row.size, alignment: .bottomTrailing)
        .clipShape(shape)
        .cmuxMobileGlassEffect(.regular.interactive(!open), in: shape)
        // Its touch area is its shape, said outright: on iOS 26.5 the dimmed pill (its opacity below)
        // lost its own, and the tap fell to the workspace row under it.
        .contentShape(shape)
        .shadow(color: .black.opacity(open ? 0.18 : 0), radius: 24, y: 8)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(open ? .isModal : [])
        .accessibilityAction(.escape) { setOpen(false) }
    }

    /// Closed: the compose icon on clear glass, the whole button. Open: New Workspace, in the accent.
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
                .frame(width: open ? panelWidth - 2 * Self.pillInset : row.size,
                       height: open ? Self.pillHeight : row.size)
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
        guard let mac = target else { return "No Mac can take a new workspace now" }
        guard isOpen else {
            return String(localized: "mobile.workspaces.new.hint", defaultValue: "Shows the ways to start a workspace", bundle: .module)
        }
        return tap?.opensAgentChat == true
            ? "Creates a workspace with an agent chat in \(Self.folderName(tap?.directory ?? "")) on \(displayName(mac))"
            : "Creates a workspace with a terminal on \(displayName(mac))"
    }

    /// The options at their natural height, measured so the panel grows to it; past its tallest (a
    /// row opened in place, a short screen, Accessibility sizes) they scroll, with no indicator (Aziz,
    /// 2026-12-10: "ideally no scroll knob"), and a row that opens scrolls up to show its choices.
    ///
    /// Always one scroll view, scrolling or not. It used to be the bare stack until the options passed
    /// the panel's tallest and a scroll view after, two views: opening Open Recent crossed that line
    /// mid-animation, so SwiftUI faded the bare stack (pinned to the panel's bottom) out and a new
    /// copy in the scroll view (pinned to its top) in, then scrolled that copy up. For a moment the
    /// panel showed two halves of its options, one sliding up (Aziz, 2026-12-17); closing the row
    /// crossed back the same way.
    private func optionsList(scrolls: Bool, height: CGFloat) -> some View {
        #if DEBUG
        WorkspaceComposeProbe.scrolled = WorkspaceComposeProbe.scrolled || scrolls
        #endif
        return ScrollViewReader { reader in
            ScrollView {
                optionsStack
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        // A row opening in place grows the panel with it, on the row's own curve; the first
                        // measure (closed) lands at once.
                        if isOpen {
                            withAnimation(Self.disclosureAnimation.unlessReduceMotion) { optionsHeight = height }
                        } else {
                            optionsHeight = height
                        }
                    }
                    #if DEBUG
                    .onAppear { WorkspaceComposeProbe.optionsAppeared += 1 }
                    #endif
            }
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.basedOnSize)
            // Until the options pass the panel's tallest there is nothing to scroll, the frame of a
            // row opening in place before the panel has grown to it included.
            .scrollDisabled(!scrolls)
            .frame(height: height)
            // A row that opened scrolls up to show its choices, once its height is known and only
            // when the options scroll; otherwise the panel grows to show them.
            .onChange(of: optionsHeight) {
                guard scrolls, let section = expanded else { return }
                withAnimation(Self.disclosureAnimation.unlessReduceMotion) { reader.scrollTo(section, anchor: .top) }
            }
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
                // 2. Open a place: a recent folder, or the Mac's folders (where a typed path goes too).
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
                    if options.directories, !browsesFolders {
                        // The Mac's Open Folder… (⌘O), a typed path: only where the Mac's folders can't
                        // be browsed (Don't Allow, an older Mac). Otherwise it is Browse Folders…'s Go to
                        // Folder…, not a row of its own (Aziz, 2026-12-10).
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

    /// New Agent Chat: a workspace whose only tab is the agent chat, in one of the Mac's workspace
    /// folders; acpmux on that Mac starts the chat there (`session/new {cwd}`). The row opens in place
    /// to the folders: one Mac's, or each Mac's under its name (the target first).
    @ViewBuilder private var newAgentChat: some View {
        let destinations = Self.ordered(agentDestinations, first: target?.id)
        if !destinations.isEmpty {
            ComposeDisclosureRow(symbol: "bubble.left.and.bubble.right", title: "New Agent Chat",
                                 detail: destinations.count == 1 ? "In a folder on \(displayName(destinations[0].mac))"
                                     : "In a folder on one of your Macs",
                                 agents: NewChatTrios.shared.agents(mac: destinations.first?.mac.id),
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
            ComposeOptionButton(symbol: CmuxSymbol.agent, title: "New \(Self.agentName(harness)) Workspace",
                                detail: "\(Self.agentName(harness)) in a terminal", agent: harness) { run { create(.agent(harness), nil) } }
                .accessibilityIdentifier("workspaces.newAgentWorkspace.\(harness)")
        } else if harnesses.count > 1 {
            ComposeDisclosureRow(symbol: CmuxSymbol.agent, title: "New Agent Workspace",
                                 detail: harnesses.map(Self.agentName).formatted(.list(type: .or)),
                                 isExpanded: expanded == .agentWorkspace) { toggle(.agentWorkspace) }
                .accessibilityIdentifier("workspaces.newAgentWorkspace")
                .id(ComposeSection.agentWorkspace)
            if expanded == .agentWorkspace {
                VStack(spacing: 0) {
                    ForEach(harnesses, id: \.self) { harness in
                        ComposeChildButton(symbol: CmuxSymbol.agent, title: Self.agentName(harness), detail: "In a terminal", agent: harness) {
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
        ComposeDisclosureRow(symbol: "clock.arrow.circlepath", title: "Open Recent",
                             detail: recents.prefix(3).map(Self.folderName).joined(separator: ", "),
                             isExpanded: expanded == .recent) { toggle(.recent) }
            .accessibilityIdentifier("workspaces.openRecent")
            .id(ComposeSection.recent)
        if expanded == .recent {
            #if DEBUG
            let _ = WorkspaceComposeProbe.recentsShown.append(recents)
            #endif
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
        ComposeDisclosureRow(symbol: "desktopcomputer", title: "Mac", detail: displayName(mac),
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

    /// A row's choices stay where they sit and are uncovered from the top as the rows under them slide
    /// down to make room: drawn only above the next row's top edge, on the rows' own curve, so no row
    /// passes over a choice's words (a plain fade drew the sliding "Browse Folders…" through the
    /// fading-in folders for about six frames; they used to drop 8 pt as well, a second motion against
    /// the rows'). Closing, they fade out in about five frames: the rows under them slide up over the
    /// room they leave, and a slower fade drew those rows over the choices' words.
    private static let expandTransition = AnyTransition.asymmetric(
        insertion: .opacity.combined(with: .modifier(active: ComposeReveal(shown: 0), identity: ComposeReveal(shown: 1))),
        removal: .opacity.animation(.easeOut(duration: 0.08))
    )

    /// A row opening or closing in place, and everything it moves: the rows, the panel growing or
    /// shrinking to them, the scroll to its choices. One critically damped curve, so nothing passes
    /// where it stops and comes back. It was the panel's morph spring (`openAnimation`, damped 0.8),
    /// and the rows overshot and bounced back (Aziz, 2026-12-19: "the rows bounce").
    static let disclosureAnimation = Animation.smooth(duration: 0.3)

    private func toggle(_ section: ComposeSection) {
        withAnimation(Self.disclosureAnimation.unlessReduceMotion) { expanded = expanded == section ? nil : section }
    }

    // MARK: Actions

    private func setOpen(_ open: Bool) {
        guard isOpen != open else { return }
        // The fades first, each in its own transaction; the morph last.
        withAnimation(ComposeFades.fill(open).unlessReduceMotion) { fades.filled = open }
        withAnimation(ComposeFades.words(open).unlessReduceMotion) { fades.words = open }
        withAnimation(ComposeFades.swap(open).unlessReduceMotion) { fades.swapped = open }
        withAnimation((open ? Self.openAnimation : Self.closeAnimation).unlessReduceMotion) {
            isOpen = open
            if !open { expanded = nil }
        }
        presented(open)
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
/// 427 at 60 fps): one group, centered in the pill. Closed, only the icon shows, in the circle's middle;
/// the group's shift from there rides the morph's spring, so the icon slides left as the pill grows and
/// the words, at full size from the first frame, come in beside it under the pill's clip. The
/// circle's icon cross-fades into the words' size of it in place about four frames in; the words fade up in about 100 ms.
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
    /// The closed circle's icon, as large as the Search button's glyph (about 23 pt in every circle
    /// the bar draws). Fixed, as that one is; the open pill's grows with the words beside it.
    static let closedFont = Font.system(size: 22, weight: .medium)

    var body: some View {
        HStack(spacing: Self.spacing) {
            ZStack {
                Image(systemName: "square.and.pencil")
                    .font(Self.closedFont)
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
        // Closed, the icon is the middle: the group moves right by half the words and their gap.
        .offset(x: open ? 0 : (wordsWidth + Self.spacing) / 2)
        .frame(width: max(room, 0))
    }
}

/// The pill's fades, apart from the morph: its accent and label color, the words, and the
/// circle's icon turning into the pill's. Each turns in its own transaction, timed from Slack's frames.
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

    /// Slack keeps the closed icon beside the words coming in for three frames, then swaps it in two (frames 211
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
private struct ComposeOptionButton: View {
    let symbol: String
    let title: String
    let detail: String
    /// A harness (`claude`, `codex`): the row draws its brand mark instead of `symbol`.
    var agent: String? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ComposeOptionLabel(symbol: symbol, title: title, detail: detail, disclosure: nil, agent: agent)
        }
        .buttonStyle(ComposeOptionStyle())
    }
}

/// A row with choices under it (folders, agents, Macs): a tap opens it in place, inside the panel,
/// instead of a system menu (which on iOS 26 morphs the whole glass panel into the menu).
private struct ComposeDisclosureRow: View {
    let symbol: String
    let title: String
    let detail: String
    /// New Agent Chat: the person's most used agents' trio in place of `symbol` (empty: the symbol).
    var agents: [String] = []
    let isExpanded: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            ComposeOptionLabel(symbol: symbol, title: title, detail: detail, disclosure: isExpanded, agents: agents)
        }
        .buttonStyle(ComposeOptionStyle())
        .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
        .accessibilityHint(isExpanded ? "Hides the choices" : "Shows the choices")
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
    /// A trio of agents' marks (``AgentTrioMark``) drawn instead of `symbol`, with no tile.
    var agents: [String] = []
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
        // One unit as it moves: the icon and the words take their places inside the row, and only
        // the row's own place animates. A row that opens in place moves the rows around it in one
        // update and grows the panel in the next; without this each icon, title and subtitle was
        // animated from whichever update last moved it, and they came apart (Aziz, 2026-12-19: "the
        // rows ... separate from their icons"; 145 pt apart on the fourth frame, read from the drawn
        // layers in `WorkspaceComposeDisclosureMotionTests`).
        .geometryGroup()
    }

    private var tileView: some View {
        ComposeOptionIcon(symbol: symbol, style: style, family: ComposeGlyphFamily(glyphSwitch), agent: agent, agents: agents,
                          column: tile)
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
    /// New Agent Chat: the person's most used agents as one trio mark, in every style. Its tiles are
    /// its own, so it takes no style tile; it overhangs the column evenly, keeping titles aligned.
    var agents: [String] = []
    let column: CGFloat
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Group {
            if agents.isEmpty {
                icon
            } else {
                AgentTrioMark(agents: agents, size: (column * 0.5).rounded())
                    .frame(width: column, height: column)
            }
        }
        .accessibilityHidden(true)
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
            // One unit as it moves, as an option's row (`ComposeOptionLabel`).
            .geometryGroup()
        }
        .buttonStyle(ComposeOptionStyle())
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

/// The top `shown` part of a row's choices, the part above the row sliding down under them
/// (`expandTransition`). Fully shown, it draws everything, the press highlight's edges as well.
private struct ComposeReveal: ViewModifier {
    let shown: CGFloat

    func body(content: Content) -> some View {
        content.clipShape(RevealShape(shown: shown))
    }

    private struct RevealShape: Shape {
        var shown: CGFloat
        var animatableData: CGFloat {
            get { shown }
            set { shown = newValue }
        }

        func path(in rect: CGRect) -> Path {
            let margin: CGFloat = 1000
            let bottom = shown >= 1 ? rect.maxY + margin : rect.minY + rect.height * max(shown, 0)
            return Path(CGRect(x: rect.minX - margin, y: rect.minY - margin,
                               width: rect.width + 2 * margin, height: bottom - rect.minY + margin))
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
    /// `toggleRecent` opens or closes the Open Recent row in place, as a tap on it does.
    case open, close, primary, toggleRecent

    static let name = Notification.Name("cmuxMobile.demo.workspaceCompose")

    @MainActor public static func post(_ request: WorkspaceComposeDemo) {
        NotificationCenter.default.post(name: name, object: request)
    }
}

/// How many times the panel's options were put on screen: once, when the button is first laid out
/// (they sit unseen behind the closed button); opening the panel or a row in it adds none
/// (`WorkspaceComposeOpenRecentTests`).
@MainActor enum WorkspaceComposeProbe {
    static var optionsAppeared = 0
    /// The options went past the panel's tallest and scrolled.
    static var scrolled = false
    /// Each order Open Recent's folders were laid out in while it was open (`ComposeMenuStableTests`).
    static var recentsShown: [[String]] = []
}
#endif

/// The room the Workspaces list leaves under its last row for the compose button's row.
struct ComposeRowRoom: ViewModifier {
    @Environment(\.cmuxMobileSearchButton) private var search

    func body(content: Content) -> some View {
        content.environment(\.cmuxMobileFloatingBottomRoom, ComposeRowLayout.room(search: search?.frame))
    }
}

/// The compose button over the Workspaces list, and the room the list leaves under its last row.
/// Its model reads the workspaces (the recent folders, ordered by the Mac's activity, which agents
/// at work move several times a second), so it comes through a `MenuSnapshot`: a Mac update re-runs
/// the reader behind the button, not the button, and while the panel is open it keeps what it
/// showed when it opened, so Open Recent's folders never move under the finger. A Mac that can no
/// longer take a workspace still reaches an open panel (it closes).
struct WorkspaceComposeHost: View {
    let host: WorkspacesList
    /// The compose button's panel is open: the inline composer steps aside.
    @State private var composeOpen = false
    /// The inline composer is open: the compose button steps aside.
    @State private var composing = false
    /// The list's room in the window, without the keyboard.
    @State private var room = CGRect.zero
    @Environment(\.cmuxMobileSearchButton) private var search
    @Environment(\.layoutDirection) private var direction

    var body: some View {
        content(ComposeRowLayout(search: search?.frame, room: room, leftToRight: direction == .leftToRight))
            // The room without the keyboard: it never moves the button. Measured behind the content,
            // which keeps its own keyboard inset (the open composer rides it).
            .background {
                Color.clear
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { room = $0 }
                    .ignoresSafeArea(.keyboard, edges: .bottom)
            }
    }

    private func content(_ row: ComposeRowLayout) -> some View {
        let host = host
        return ZStack {
            host.inlineComposer(composeOpen: composeOpen, row: row, expanded: $composing)
            MenuSnapshotHost(passesWhileOpen: { $0.target != $1.target }, read: { host.composeModel() }) { model, snapshot in
                host.composeButton(model, row: row) { open in
                    snapshot.setPresented(open)
                    composeOpen = open
                }
            }
            .opacity(composing ? 0 : 1)
            .scaleEffect(composing ? 0.6 : 1, anchor: .bottomTrailing)
            .allowsHitTesting(!composing)
            .accessibilityHidden(composing)
            .animation(InlineTaskComposer.morph, value: composing)
        }
    }
}

/// The compose panel's values (`WorkspacesList.composeModel()`), not its actions.
struct WorkspaceComposeModel: Equatable {
    var target: MacDevice?
    var showsMacPicker: Bool
    var sameNames: MacNameDisambiguation
    var recents: [String]
    var tap: NewWorkspaceTap?
    var options: WorkspaceCreationOptions?
    var macs: [MacDevice]
    var canNewGroup: Bool
    var agentDestinations: [NewAgentChatDestination]
    var browsesFolders: Bool
}

/// The agent rows' brand marks (Aziz, 2026-12-15: "for claude and codex here we should use the Claude
/// Code and Codex icons"): a harness with a mark draws it; any other keeps buddy.
enum ComposeAgentMark {
    static func has(_ harness: String) -> Bool { AgentBrandCatalog.spec(forAgent: harness, pointSize: 16) != nil }
}
#endif
