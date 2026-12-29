#if os(iOS)
import CmuxAgentBrands
import CmuxMobileAgentChat
import CmuxMobileDesign
import CmuxMobileModel
import CmuxMobileSupport
import CmuxSpinner
import PhotosUI
import SwiftUI
import UIKit

private let theme = CmuxMobileTheme.standard

/// New task, inline: a composer bar at the bottom of the Workspaces list, beside the compose
/// button, so a task starts from the list itself without a screen of its own (Aziz, 2026-12-12,
/// after the ChatGPT app's Codex list: "a composer bar sits inline at the bottom").
///
/// At rest it is a glass capsule naming the Mac a task starts on. A tap is a tap in its text: the
/// keyboard comes up at once and the capsule opens into a card above it, the list dimmed behind,
/// with where the chat runs (Mac, folder) above the card and the agent and send in its bottom row.
/// The draft grows a line at a time up to ``maxLines``, then scrolls. Send starts a new agent chat
/// (a GUI agent session, never a terminal) through ``WorkspaceCreator/startTask(_:)``: a workspace
/// whose chat gets the prompt as its first message, and the person stays on the list: the new row comes in at its place, and the
/// capsule says where it started. A tap on the dimmed list, or swiping the keyboard away, closes
/// it and keeps the draft in the capsule. A start the phone or the Mac refuses keeps the draft and
/// says why under it.
///
/// The draft is the creator's (``WorkspaceCreator/taskDraft``), so it outlives the list's page and
/// a Mac's refusal gives it back here.
struct InlineTaskComposer: View {
    @Bindable var creator: WorkspaceCreator
    let sameNames: MacNameDisambiguation
    /// The compose button's panel is open over it: the bar steps aside.
    let composeOpen: Bool
    /// Open (focused): the host hides the compose button.
    @Binding var expanded: Bool
    /// Opens a workspace the bar made, once the Mac has made it (the list's `openWorkspace`).
    var open: (Workspace) -> Void = { _ in }

    @FocusState private var focused: Bool
    /// Settings > Composer > New tasks start (`SettingsStore.newTaskLaunch`).
    @AppStorage(SettingsStore.newTaskLaunchKey) private var launchPreference = TaskLaunch.chat.rawValue
    @State private var phase: InlineComposerAgents = .idle
    @State private var sending = false
    /// The one workspace a send is making (its placeholder id): send keeps its spinner until the
    /// Mac makes it, then it opens (Aziz, 2026-12-21: open it as soon as it's available).
    @State private var awaiting: String?
    /// Why the last start didn't go, under the draft; cleared by an edit.
    @State private var failure: String?
    /// "Started on <Mac>" in the capsule for a moment after a send.
    @State private var started: String?
    /// "Starting on <Mac>" in the capsule, shimmering like a working row, while the awaited
    /// workspace is made (Aziz, 2026-12-21: where "Started" shows, not a spinner in the open card).
    @State private var starting: String?
    @State private var startedToken = 0
    @State private var startedLabel = "Task started"
    // Attachments (the attach menu in the open card's bottom row).
    @State private var choosingPhotos = false
    @State private var choosingFiles = false
    @State private var usingCamera = false
    /// Photos and files still being read (send waits for them).
    @State private var loadingAttachments = 0
    /// Why the last picked file wasn't added (too large, unreadable, over the limit).
    @State private var attachRefusal: String?
    /// What the menus do, kept for the composer's life (`InlineComposerMenus`).
    @State private var menuActions = InlineComposerMenuActions()
    /// What the bottom row's menus show, the same object while it is equal (`InlineComposerMenus`).
    @State private var keptMenus = InlineComposerMenusModel.Kept()
    /// The default folder held while the composer is open (``holdDefaultFolder()``).
    @State private var heldFolder: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize

    // MARK: Metrics (the chat composer's, ChatComposerMetrics, so the two read as one family)

    /// The capsule at rest: the compose button's height, so the two sit on one line.
    static let restHeight: CGFloat = WorkspaceComposeButton.size
    /// The space between the capsule and the compose button.
    static let buttonGap: CGFloat = 10
    /// The open card's corners, and its sides' distance to the screen's with the keyboard up.
    static let cardRadius: CGFloat = 22
    static let openSideMargin: CGFloat = 12
    /// The open card's widest (an unfolded phone, an iPad's list column).
    static let maxOpenWidth: CGFloat = 640
    static let maxLines = 8
    static let sendCircle: CGFloat = 32
    static let target: CGFloat = 44
    /// The chips above the card.
    static let chipHeight: CGFloat = 32

    private var draft: TaskDraft { creator.taskDraft }
    private var mac: MacDevice? { creator.taskMac(for: draft) }
    private var catalog: AgentCatalog? { if case .loaded(_, let catalog) = phase { catalog } else { nil } }

    /// Why nothing can start at all (no Mac, no agent): the capsule says so and takes no tap.
    private var unavailable: TaskStartBlocker? {
        switch creator.taskBlocker(draft) {
        case .noMac: .noMac
        case .noAgentSetUp: .noAgentSetUp
        default: nil
        }
    }

    private var hasDraft: Bool { !draft.trimmedPrompt.isEmpty }
    private var hasAttachments: Bool { !draft.images.isEmpty || !draft.files.isEmpty || loadingAttachments > 0 }
    /// A picker is up: it takes the keyboard, and the composer stays open under it.
    /// A picker or Browse Folders… (its first-use note, then the folder browser) is on screen.
    private var picking: Bool {
        choosingPhotos || choosingFiles || usingCamera
            || creator.folders.browsing?.choosing == true || creator.folders.asking?.choosing == true
    }
    private var attaching: InlineComposerAttaching { InlineComposerAttaching(creator: creator) }

    var body: some View {
        ZStack(alignment: .bottom) {
            // The list stays in view, dimmed: a tap on it closes the composer and keeps the draft.
            if expanded {
                Color.cmuxMobileBackground.opacity(0.62)
                    .ignoresSafeArea()
                    .contentShape(.rect)
                    .onTapGesture { focused = false }
                    .transition(.opacity)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 10) {
                if expanded {
                    placeRow
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                card
            }
            .frame(maxWidth: expanded ? Self.maxOpenWidth : .infinity)
            .padding(.leading, expanded ? Self.openSideMargin : theme.metrics.sideMargin)
            .padding(.trailing, expanded ? Self.openSideMargin
                     : theme.metrics.sideMargin + WorkspaceComposeButton.size + Self.buttonGap)
            .padding(.bottom, expanded ? 8 : WorkspaceComposeButton.gap)
            .opacity(composeOpen ? 0 : 1)
            .allowsHitTesting(!composeOpen)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        // At rest the keyboard (the list's search) never lifts it; open, it rides the keyboard.
        .ignoresSafeArea(.keyboard, edges: expanded ? [] : .bottom)
        .animation(reduceMotion ? nil : Self.morph, value: expanded)
        .animation(reduceMotion ? nil : .cmuxMobileSmooth, value: composeOpen)
        .onChange(of: focused) { _, now in
            // A picker takes the keyboard: the composer stays open under it, and refocuses after.
            if picking { return }
            guard expanded != now else { return }
            // The morph starts on the next main-loop turn, after the field's become/resign and the
            // keyboard's input-view reload (about 100 ms on an iPhone 16) have run: started in the
            // same update, the spring's first frames waited on that work (Animation Hitches trace,
            // 2026-12-15: 20 hitches opening and closing, worst 150 ms).
            Task { @MainActor in
                await Task.yield()
                if focused == now, !picking, expanded != now { expanded = now }
            }
        }
        // Torn down while open (the page went away): a held default doesn't stay in the draft.
        .onDisappear { releaseHeldFolder() }
        .onChange(of: picking) { _, now in
            if !now, expanded { focused = true }
        }
        .modifier(InlineComposerPickers(
            attaching: attaching, photos: $choosingPhotos, camera: $usingCamera, files: $choosingFiles,
            loading: $loadingAttachments, refusal: $attachRefusal))
        .onChange(of: expanded) { _, now in
            if focused != now { focused = now }
        }
        // A start the Mac refused gives the draft back to the creator, with the Mac's words.
        .onChange(of: awaiting.flatMap { creator.phases[$0] }) { _, phase in made(phase) }
        .onChange(of: creator.taskRefusal, initial: true) { _, why in
            if let why { failure = why }
        }
        // The Mac's agents, once the composer opens (each Mac its own; a switch reloads).
        .task(id: expanded ? mac?.id : nil) {
            // A held default is one Mac's: let it go before holding this Mac's.
            releaseHeldFolder()
            guard expanded, mac != nil else { return }
            holdDefaultFolder()
            await loadCatalog()
            // A Mac that couldn't answer is asked again by itself while the composer is open, with
            // the folder browser's jittered backoff; the chip says it can't load meanwhile.
            var attempt = 0
            while case .failed = phase, !Task.isCancelled {
                attempt += 1
                do { try await Task.sleep(for: MacFolderRetry.delay(attempt: attempt, jitter: .random(in: 0...1))) } catch { return }
                await loadCatalog(quietly: true)
            }
        }
        #if DEBUG
        .modifier(InlineComposerDemoHooks(creator: creator, focus: { focused = $0 }, send: send))
        #endif
    }

    /// The capsule's morph into the card: quick to open and a little slower to settle, like the
    /// compose button's (`WorkspaceComposeButton.openAnimation`).
    static let morph = Animation.spring(response: 0.34, dampingFraction: 0.86)

    // MARK: The card

    private var card: some View {
        let shape = RoundedRectangle(cornerRadius: expanded ? Self.cardRadius : Self.restHeight / 2, style: .continuous)
        return VStack(alignment: .leading, spacing: 0) {
            if expanded, hasAttachments {
                InlineComposerAttachmentStrip(creator: creator, loading: loadingAttachments, disabled: sending)
                    .padding(.top, 8)
                    .transition(.opacity)
            }
            HStack(alignment: expanded ? .top : .center, spacing: 10) {
                if !expanded { leadingMark }
                if !expanded, let starting {
                    ShimmerText(text: starting, style: .body)
                        .font(theme.type.body)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(starting)
                        .accessibilityIdentifier("workspaces.inlineComposer.starting")
                } else {
                    field
                }
                // At rest a draft's attachments still show, as a count beside its first line.
                if !expanded, draft.images.count + draft.files.count > 0 {
                    Label("\(draft.images.count + draft.files.count)", systemImage: "paperclip")
                        .labelStyle(.titleAndIcon)
                        .font(theme.type.meta.weight(.medium))
                        .foregroundStyle(theme.colors.label2.color)
                        .fixedSize()
                        .accessibilityLabel(attachmentSummary)
                        .accessibilityIdentifier("workspaces.inlineComposer.attachmentCount")
                }
            }
            .padding(.leading, expanded ? 16 : 18)
            .padding(.trailing, expanded ? 16 : 18)
            .padding(.top, expanded ? 14 : 0)
            .frame(minHeight: expanded ? nil : Self.restHeight)
            if expanded {
                if let failure { failureLine(failure) } else if let attachRefusal { failureLine(attachRefusal) }
                bottomRow
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipShape(shape)
        .cmuxMobileGlassEffect(.regular.interactive(!expanded), in: shape)
        .contentShape(shape)
        // At rest the whole capsule is the field's target, not only its words.
        .onTapGesture {
            guard !expanded, unavailable == nil else { return }
            focused = true
        }
        .shadow(color: .black.opacity(expanded ? 0.16 : 0), radius: 20, y: 6)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("workspaces.inlineComposer")
    }

    /// The draft. At rest its first line (or what it would start on), open the whole draft.
    private var field: some View {
        TextField(placeholder, text: promptBinding, axis: .vertical)
            .font(theme.type.body)
            .foregroundStyle(theme.colors.label.color)
            .lineLimit(expanded ? 1...Self.maxLines : 1...1)
            // At rest the capsule's words sit centered; open, the draft reads from the leading edge.
            .multilineTextAlignment(expanded || !draft.prompt.isEmpty ? .leading : .center)
            .focused($focused)
            // Prompts are code-like: no autocorrect, no capitals (full verify D5).
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            // Not disabled while sending: a disabled field gives its focus up and takes it back once
            // enabled again, which reopened the composer after a start (UI test, 2026-12-12). Edits
            // made while a start is on its way are ignored in `promptBinding` instead.
            .disabled(unavailable != nil)
            // At rest the capsule takes the tap (see `card`), so the field is not a second target.
            .allowsHitTesting(expanded)
            .accessibilityLabel(expanded ? "Task" : "New task")
            .accessibilityHint(unavailable?.message ?? (expanded ? "" : "Describe a task to start it from here"))
            .accessibilityIdentifier("workspaces.inlineComposer.field")
    }

    private var promptBinding: Binding<String> {
        Binding(get: { creator.taskDraft.prompt }, set: { text in
            // A focused vertical field writes its text back unchanged: only a real edit clears a
            // refusal (reopening the composer wiped the Mac's reason, UI test 2026-12-12).
            guard !sending, text != creator.taskDraft.prompt else { return }
            creator.taskDraft.prompt = text
            if failure != nil { failure = nil }
            if creator.taskRefusal != nil { creator.taskRefusal = nil }
        })
    }

    private var placeholder: String {
        if let started, !expanded { return started }
        switch unavailable {
        case .noMac: return "No Mac is online"
        case .noAgentSetUp: return "Set up an agent on your Mac"
        default: break
        }
        if expanded { return "Describe a task for \(agentName ?? "the agent")" }
        // At rest just "New Task", centered (Aziz, 2026-12-21); the Mac shows in the open card.
        return "New Task"
    }

    /// The capsule's leading mark: the agent that would run the task, a check just after a start,
    /// a warning while a refused draft waits.
    private enum LeadingMark: Hashable { case starting, started, failed, agent(String?) }

    private var leadingMarkKind: LeadingMark {
        if starting != nil { return .starting }
        if started != nil { return .started }
        if failure != nil { return .failed }
        return .agent(agentFamily)
    }

    /// One mark at a time, never two: the old one shrinks away before the new one grows in, so a
    /// swap (agent to warning, warning to check) never draws them over each other mid-animation.
    private var leadingMark: some View {
        ZStack {
            leadingMarkImage(leadingMarkKind)
                .id(leadingMarkKind)
                .transition(Self.markSwap)
        }
        .frame(width: 22, height: 22)
        .animation(reduceMotion ? nil : .default, value: leadingMarkKind)
        .accessibilityHidden(true)
    }

    @ViewBuilder private func leadingMarkImage(_ kind: LeadingMark) -> some View {
        switch kind {
        case .starting:
            CmuxSpinner(role: .inline)
        case .started:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(Color.cmuxMobileSuccess)
                .font(.body.weight(.semibold))
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Color.cmuxMobileWarning)
                .font(.body.weight(.semibold))
        case .agent(let family):
            AgentBrandMark(agent: family, size: 18, style: .brand)
        }
    }

    /// Out in 0.12 s, in after it: the two marks never share a frame.
    static let markSwap = AnyTransition.asymmetric(
        insertion: .scale(scale: 0.5).combined(with: .opacity)
            .animation(.spring(response: 0.26, dampingFraction: 0.8).delay(0.12)),
        removal: .scale(scale: 0.5).combined(with: .opacity)
            .animation(.easeIn(duration: 0.12))
    )

    private func failureLine(_ text: String) -> some View {
        Label {
            Text(text)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
        }
        .font(theme.type.meta)
        .foregroundStyle(Color.cmuxMobileDanger)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .transition(.opacity)
        .accessibilityIdentifier("workspaces.inlineComposer.failure")
    }

    /// The agent (its menu: the Mac's agents) and send.
    private var bottomRow: some View {
        HStack(spacing: 2) {
            InlineComposerMenus(reading: keptMenus.reading(menusModel), actions: wiredMenuActions)
                .equatable()
            Spacer(minLength: 0)
            sendButton
        }
        .padding(.leading, 8)
        .padding(.trailing, 6)
        .padding(.vertical, 6)
    }

    private var sendButton: some View {
        let ready = hasDraft && !sending && loadingAttachments == 0
        return Button(action: send) {
            ZStack {
                if sending {
                    // Its ink is a parameter: `.tint` doesn't reach it (dark mode drew it white on white).
                    CmuxSpinner(tint: Color.cmuxMobileOnAccent, role: .inline)
                } else {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(ready ? Color.cmuxMobileOnAccent : Color(uiColor: .tertiaryLabel))
                }
            }
            .frame(width: Self.sendCircle, height: Self.sendCircle)
            .cmuxMobilePressBackground(hasDraft ? Color.cmuxMobileAccent : Color.cmuxMobileFill, in: .circle)
            .padding((Self.target - Self.sendCircle) / 2)
            .contentShape(.circle)
        }
        .buttonStyle(.cmuxPressFillInLabel)
        .disabled(!ready)
        .animation(.cmuxMobileSnap.unlessReduceMotion, value: hasDraft)
        .animation(.cmuxMobileSnap.unlessReduceMotion, value: sending)
        .accessibilityLabel(sending ? "Starting task" : "Start task")
        .accessibilityIdentifier("workspaces.inlineComposer.send")
    }

    private var attachmentSummary: String {
        [draft.images.count == 0 ? nil : "\(draft.images.count) photo\(draft.images.count == 1 ? "" : "s")",
         draft.files.count == 0 ? nil : "\(draft.files.count) file\(draft.files.count == 1 ? "" : "s")"]
            .compactMap { $0 }.joined(separator: ", ")
    }

    // MARK: Where it runs

    /// The folder and the device picker, above the card, read through a
    /// `MenuSnapshot`: the Mac's recent folders reorder as its agents work, and the composer's own
    /// body never reads them, so neither an open menu nor the card is rebuilt by it.
    private var placeRow: some View {
        InlineComposerPlaceRow(creator: creator, sameNames: sameNames, actions: wiredMenuActions, sending: sending)
            .equatable()
    }

    /// The menus' build counters' prefix: this composer's creator's (`MenuBuildProbe`, DEBUG tests).
    static func probe(_ creator: WorkspaceCreator) -> String {
        "inline.\(UInt(bitPattern: ObjectIdentifier(creator).hashValue))"
    }

    static func placeModel(_ creator: WorkspaceCreator, sameNames: MacNameDisambiguation) -> InlineComposerPlaceModel {
        let draft = creator.taskDraft
        let mac = creator.taskMac(for: draft)
        let recent = mac.map { creator.taskFolders(on: $0.id) } ?? []
        let folder = mac.flatMap { creator.taskFolder(for: draft, on: $0.id) }
        // Every Mac of the team, one or many, online or not: the picker never leaves the composer
        // (2026-12-22: listing only the Macs that could start, and only when there were two, took
        // it away whenever the others went offline).
        let macs = creator.taskMacChoices.map {
            InlineComposerPlaceModel.Mac(id: $0.id, name: sameNames.displayName($0.mac), unavailable: $0.unavailable.map(TaskMacStateText.init(state:)).map { text in text.words })
        }
        let shown = mac?.id ?? creator.unavailablePick(draft)?.id
        return InlineComposerPlaceModel(
            macs: macs,
            mac: macs.first { $0.id == shown },
            folders: (folder.map { recent.contains($0) ? [] : [$0] } ?? []) + recent,
            folder: folder,
            browses: mac.map { creator.folders.offersBrowsing(on: $0.id) } ?? false
        )
    }

    /// The bottom row's menus' values (`InlineComposerMenus`): equal from one keystroke to the next.
    private var menusModel: InlineComposerMenusModel {
        let agents: InlineComposerMenusModel.Agents = switch phase {
        case .idle: .idle
        case .loading: .loading
        case .failed(_, let message): .failed(message)
        case .loaded(_, let catalog): .loaded(catalog.harnesses)
        }
        var startModels: [String: String] = [:]
        for harness in catalog?.harnesses ?? [] {
            if let name = startModel(harness)?.displayName { startModels[harness.id] = name }
        }
        var effort: InlineComposerMenusModel.Effort?
        if let harness = shownHarness, let current = shownEffort {
            let levels = harness.efforts(model: shownModelID)
            if !levels.isEmpty {
                effort = .init(levels: levels, current: current, defaultLevel: harness.defaultEffort(model: shownModelID),
                               title: levels.first { $0.id == current }?.name ?? AgentSettingChoice.name(for: current))
            }
        }
        return InlineComposerMenusModel(
            agents: agents, sending: sending, photosFull: attaching.photosFull, filesFull: attaching.filesFull,
            pasteboardHasImages: UIPasteboard.general.hasImages, attachmentSummary: attachmentSummary,
            chipTitle: agentChipTitle, family: agentFamily, shownHarnessID: shownHarness?.id, shownModelID: shownModelID,
            startModels: startModels, effort: effort
        )
    }

    /// The kept actions object, its closures set to this run's.
    private var wiredMenuActions: InlineComposerMenuActions {
        let actions = menuActions
        let attaching = attaching
        let loading = $loadingAttachments
        actions.probe = Self.probe(creator)
        actions.photos.run = { _ in choosingPhotos = true }
        actions.camera.run = { _ in usingCamera = true }
        actions.files.run = { _ in choosingFiles = true }
        // task-owner: the pasted images' encodes.
        actions.paste.run = { _ in Task { await attaching.pastePhotos(loading: loading) } }
        actions.pick.run = { pick($0.harness, model: $0.model) }
        actions.effort.run = { level in if let harness = shownHarness { setEffort(level, harness) } }
        // The row already checked, on a draft that names no Mac: a pick of the Mac shown, which keeps
        // the agent and folder shown with it.
        actions.chooseMac.run = { id in
            creator.taskDraft.chooseMac(id, keepingPicks: creator.taskDraft.macID == nil && id == mac?.id)
        }
        actions.chooseFolder.run = { path in
            guard let mac else { return }
            // The person's own pick: no longer a held default.
            heldFolder = nil
            if creator.taskDraft.macID == nil || creator.taskDraft.macID == mac.id {
                // The Mac shown is the draft's: naming it keeps the agent, model and effort picked
                // (`chooseFolder` treats a nil Mac as a switch and clears them).
                creator.taskDraft.chooseMac(mac.id, keepingPicks: true)
                creator.taskDraft.directory = path
            } else {
                creator.taskDraft.chooseFolder(path, on: mac.id)
            }
        }
        actions.browse.run = { _ in
            if let mac { creator.folders.browse(macID: mac.id, macName: sameNames.displayName(mac), choosing: true) }
        }
        return actions
    }

    /// The effort the task runs at: the one picked, else the person's last for the model, else the
    /// model's default (``WorkspaceCreator/settled(_:harness:catalog:)``, what Send starts).
    private var shownEffort: String? {
        guard let catalog, let harness = shownHarness else { return nil }
        let pick = draft.picks.first.flatMap { $0.harness == harness.id ? $0 : nil } ?? TaskAgentPick(harness: harness.id)
        return creator.settled(pick, harness: harness, catalog: catalog).effort
    }

    private func setEffort(_ level: String, _ harness: AgentHarnessChoice) {
        var pick = draft.picks.first.flatMap { $0.harness == harness.id ? $0 : nil }
            ?? TaskAgentPick(harness: harness.id, name: harness.name, family: harness.family)
        pick.model = pick.model ?? shownModelID
        pick.effort = level
        creator.taskDraft.picks = [pick]
    }

    /// The model `harness` starts on: the one shown for the agent in use, else its settled default.
    private func startModel(_ harness: AgentHarnessChoice) -> AgentModelChoice? {
        if harness.id == shownHarness?.id { return shownModel }
        guard let catalog else { return nil }
        return harness.model(creator.settled(TaskAgentPick(harness: harness.id), harness: harness, catalog: catalog).model)
    }

    private func pick(_ harness: AgentHarnessChoice, model: String?) {
        creator.taskDraft.picks = [TaskAgentPick(harness: harness.id, model: model, name: harness.name, family: harness.family)]
    }

    // MARK: The agent

    /// The agent the task starts: the one picked, else the Mac's own default.
    private var shownHarness: AgentHarnessChoice? {
        guard let catalog else { return nil }
        if let pick = draft.picks.first, let harness = catalog.harness(pick.harness) { return harness }
        return Self.defaultHarness(catalog)
    }

    private var agentName: String? {
        shownHarness?.name ?? draft.picks.first?.name
    }

    private var agentFamily: String? {
        shownHarness?.family ?? draft.picks.first?.family ?? draft.picks.first?.harness
    }

    /// The model the task runs: the one picked, else the person's last pick for the agent or the
    /// Mac's own default (``WorkspaceCreator/settled(_:harness:catalog:)``, what Send starts).
    private var shownModelID: String? {
        guard let catalog, let harness = shownHarness else { return nil }
        let pick = draft.picks.first.flatMap { $0.harness == harness.id ? $0 : nil } ?? TaskAgentPick(harness: harness.id)
        return creator.settled(pick, harness: harness, catalog: catalog).model
    }

    private var shownModel: AgentModelChoice? { shownHarness?.model(shownModelID) }

    private var agentChipTitle: String {
        switch phase {
        case .loading: return "Loading models…"
        case .failed: return "Couldn't load models"
        case .loaded(_, let catalog) where catalog.harnesses.isEmpty: return "No agents"
        default: return shownModel?.displayName ?? shownModelID ?? agentName ?? "Agent"
        }
    }

    /// What a task with no pick starts: the Mac's own last pick, else its default (New Task's rule).
    static func defaultHarness(_ catalog: AgentCatalog) -> AgentHarnessChoice? {
        catalog.resolve(.macDefault)?.harness ?? catalog.defaultChoice
    }

    // MARK: Actions

    /// With no folder picked, a task starts in the Mac's most recent project folder, an order its
    /// agents at work change several times a second: open, the composer holds the one its chip
    /// shows, so the chip never flips under the finger and the task starts where it said. Closed,
    /// a default nobody picked is let go, and the next opening takes the newest.
    private func holdDefaultFolder() {
        guard let mac, creator.taskDraft.directory == nil,
              let folder = creator.taskFolder(for: creator.taskDraft, on: mac.id) else { return }
        creator.taskDraft.directory = folder
        heldFolder = folder
    }

    private func releaseHeldFolder() {
        if let held = heldFolder, creator.taskDraft.directory == held { creator.taskDraft.directory = nil }
        heldFolder = nil
    }

    /// `quietly`: a retry after a failure, which keeps the failure on the chip until it answers.
    private func loadCatalog(quietly: Bool = false) async {
        guard let mac else { return }
        if case .loaded(let id, _) = phase, id == mac.id { return }
        if !quietly { phase = .loading }
        do {
            let catalog = try await creator.agentCatalog(on: mac.id)
            guard !Task.isCancelled else { return }
            // Picks the Mac no longer offers (or can't run now) are dropped.
            creator.taskDraft.picks = creator.taskDraft.picks.filter { catalog.harness($0.harness)?.canStart == true }
            phase = .loaded(mac.id, catalog)
        } catch {
            guard !Task.isCancelled else { return }
            phase = .failed(mac.id, UserFacingError.message(error))
        }
    }

    /// Starts the task. It waits for the Mac's agents when they are still loading (send shows its
    /// spinner), then names the agent and its settings, as New Task's Start did.
    private func send() {
        guard !sending, hasDraft else { return }
        if let blocker = creator.taskBlocker(draft) {
            fail(blocker.message)
            return
        }
        sending = true
        failure = nil
        attachRefusal = nil
        // task-owner: one catalog wait for this send; the composer's own load answers it.
        Task { @MainActor in
            if catalog == nil { await loadCatalog() }
            finishSending()
        }
    }

    private func finishSending() {
        defer { sending = false }
        guard let catalog else {
            if case .failed(_, let message) = phase { fail(message) } else { fail("Couldn't load this Mac's agents.") }
            return
        }
        var task = creator.taskDraft
        // The bar starts an agent chat (Aziz, 2026-12-12: "for launching GUI agent sessions, not
        // terminal sessions"), or a terminal when Settings > Composer > New tasks start says so
        // (Aziz, 2026-12-15), whatever New Task's last launch was.
        task.launch = TaskLaunch(rawValue: launchPreference) ?? .chat
        if task.picks.isEmpty, let harness = Self.defaultHarness(catalog) {
            task.picks = [TaskAgentPick(harness: harness.id, name: harness.name, family: harness.family)]
        }
        guard !task.picks.isEmpty else {
            fail(catalog.harnesses.isEmpty ? TaskStartBlocker.noAgentSetUp.message : TaskStartBlocker.noAgent.message)
            return
        }
        task.picks = task.picks.map { pick in
            guard let harness = catalog.harness(pick.harness) else { return pick }
            var pick = creator.settled(pick, harness: harness, catalog: catalog)
            if pick.family == nil { pick.family = harness.family }
            return pick
        }
        let where_ = creator.taskMac(for: task).map { sameNames.displayName($0) }
        // The task starts in the held default (`task` keeps it), but the setup remembered for the
        // next task keeps no folder nobody picked.
        let held = heldFolder.flatMap { creator.taskDraft.directory == $0 ? $0 : nil }
        if held != nil { creator.taskDraft.directory = nil }
        let made = creator.startTask(task)
        guard !made.isEmpty else {
            // Not started: the draft stays open on the folder its chip shows.
            if let held, creator.taskDraft.directory == nil { creator.taskDraft.directory = held }
            fail(creator.taskBlocker(task)?.message ?? "Couldn't start the task.")
            return
        }
        heldFolder = nil
        theme.haptics.impactLight()
        failure = nil
        if made.count == 1, let id = made.first?.id, creator.phases[id] == .pending {
            // One workspace: the bar collapses at once and says "Starting on <Mac>" (shimmering)
            // where "Started" will show; once the Mac makes it, it opens (`made`).
            awaiting = id
            if focused { focused = false } else { expanded = false }
            withAnimation(.cmuxMobileSmooth.unlessReduceMotion) {
                started = nil
                starting = where_.map { "Starting on \($0)" } ?? "Starting task"
            }
            startedLabel = where_.map { "Started on \($0)" } ?? "Task started"
            return
        }
        // The keyboard goes first; `onChange(of: focused)` collapses the card on the next turn, so
        // the resign's input-view work never lands in the morph's first frame. Unfocused already
        // (a picker had the keyboard), it collapses now.
        if focused { focused = false } else { expanded = false }
        flashStarted(where_.map { "Started on \($0)" } ?? "Task started")
    }

    /// The awaited workspace's creation answered: made, it opens and the bar closes; refused, the
    /// spinner stops and the Mac's reason shows under the draft (given back by the creator).
    private func made(_ phase: WorkspaceCreator.Phase?) {
        guard awaiting != nil, let phase, phase != .pending else { return }
        awaiting = nil
        sending = false
        withAnimation(.cmuxMobileSmooth.unlessReduceMotion) { starting = nil }
        switch phase {
        case .created(let realID):
            flashStarted(startedLabel)
            if let workspace = creator.workspace(id: realID) { open(workspace) }
        case .failed(let message):
            // Refused: the bar opens again on the draft the creator gave back, saying why.
            if creator.taskRefusal == nil { fail(message) }
            expanded = true
        case .pending:
            break
        }
    }

    private func fail(_ message: String) {
        failure = message
        theme.haptics.warning()
    }

    private func flashStarted(_ text: String) {
        startedToken += 1
        let token = startedToken
        withAnimation(.cmuxMobileSmooth.unlessReduceMotion) { started = text }
        // task-owner: clears this send's "Started" once it has been read, unless another send replaced it.
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.6))
            guard token == startedToken else { return }
            #if DEBUG
            // `-cmux-mobile-inline-composer-hold`: the state captures keep "Started on …" up.
            if CommandLine.arguments.contains("-cmux-mobile-inline-composer-hold") { return }
            #endif
            withAnimation(.cmuxMobileSmooth.unlessReduceMotion) { started = nil }
        }
    }
}

/// The composer's agents: not read yet, reading, read for a Mac, or refused.
enum InlineComposerAgents: Equatable {
    case idle
    case loading
    case loaded(String, AgentCatalog)
    case failed(String, String)

    static func == (a: Self, b: Self) -> Bool {
        switch (a, b) {
        case (.idle, .idle), (.loading, .loading): true
        case (.loaded(let x, let c), .loaded(let y, let d)): x == y && c.harnesses == d.harnesses
        case (.failed(let x, let m), .failed(let y, let n)): x == y && m == n
        default: false
        }
    }
}

#if DEBUG
/// The `inline-composer` demo's and captures' hand on the composer (DemoDriver), and
/// `-cmux-mobile-inline-composer STATE` (open, typing, multiline, send), applied once the list
/// has a Mac, for the state captures.
public enum InlineComposerDemo: Sendable {
    case open, close, type(String), send

    static let name = Notification.Name("cmuxMobile.demo.inlineComposer")

    @MainActor public static func post(_ request: InlineComposerDemo) {
        NotificationCenter.default.post(name: name, object: Box(request))
    }

    final class Box: @unchecked Sendable {
        let request: InlineComposerDemo
        init(_ request: InlineComposerDemo) { self.request = request }
    }

    static let short = "fix the flaky reconnect test in cmux-tui"
    static let long = """
    Profile the Workspaces list on 1,000 workspaces and find what re-renders on every Mac update.
    Keep the fix small, add a bench row for it,
    and open a PR against feat-cmux-next with before and after numbers.
    """
}

private struct InlineComposerDemoHooks: ViewModifier {
    let creator: WorkspaceCreator
    let focus: (Bool) -> Void
    let send: () -> Void
    @State private var applied = false

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: InlineComposerDemo.name)) { note in
                guard let request = (note.object as? InlineComposerDemo.Box)?.request else { return }
                apply(request)
            }
            .task(id: creator.targetMac?.id) {
                guard !applied, creator.targetMac != nil,
                      let index = CommandLine.arguments.firstIndex(of: "-cmux-mobile-inline-composer"),
                      CommandLine.arguments.indices.contains(index + 1) else { return }
                applied = true
                try? await Task.sleep(for: .seconds(1.5))
                switch CommandLine.arguments[index + 1] {
                case "open": apply(.open)
                case "typing": apply(.type(InlineComposerDemo.short)); apply(.open)
                case "multiline": apply(.type(InlineComposerDemo.long)); apply(.open)
                case "draft": apply(.type(InlineComposerDemo.short))
                case "send":
                    apply(.type(InlineComposerDemo.short)); apply(.open)
                    try? await Task.sleep(for: .seconds(0.8))
                    apply(.send)
                default: break
                }
            }
    }

    @MainActor private func apply(_ request: InlineComposerDemo) {
        switch request {
        case .open: focus(true)
        case .close: focus(false)
        case .type(let text): creator.taskDraft.prompt = text
        case .send: send()
        }
    }
}
#endif

/// The composer's place row: Equatable on what it is handed, so a letter typed (a run of the
/// composer's body) never runs it; only its own reading of the creator does, through the
/// `MenuSnapshotHost`, and that one skips a reading equal to the last.
struct InlineComposerPlaceRow: View, Equatable {
    let creator: WorkspaceCreator
    let sameNames: MacNameDisambiguation
    let actions: InlineComposerMenuActions
    /// A start is on its way: where it runs is settled, so neither menu opens. The last field: SwiftUI
    /// can compare the fields' bytes instead of asking `==`, and a Bool between two references leaves
    /// padding there that is never equal for sure, which ran the row again on every letter typed.
    let sending: Bool

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.creator === rhs.creator && lhs.actions === rhs.actions && lhs.sameNames == rhs.sameNames
            && lhs.sending == rhs.sending
    }

    var body: some View {
        let creator = creator
        let sameNames = sameNames
        let actions = actions
        let sending = sending
        MenuSnapshotHost(same: InlineComposerPlaceModel.same, passesWhileOpen: { $0.mac != $1.mac },
                         read: { InlineTaskComposer.placeModel(creator, sameNames: sameNames) }) { model, _ in
            InlineComposerPlaceMenus(model: model, sending: sending, probe: InlineTaskComposer.probe(creator), actions: actions)
                .equatable()
        }
    }
}
#endif
