#if os(iOS)
import CmuxAgentBrands
import CmuxMobileAgentChat
import CmuxMobileDesign
import CmuxMobileModel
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

    @FocusState private var focused: Bool
    /// Settings > Composer > New tasks start (`SettingsStore.newTaskLaunch`).
    @AppStorage(SettingsStore.newTaskLaunchKey) private var launchPreference = TaskLaunch.chat.rawValue
    @State private var phase: InlineComposerAgents = .idle
    @State private var sending = false
    /// Why the last start didn't go, under the draft; cleared by an edit.
    @State private var failure: String?
    /// "Started on <Mac>" in the capsule for a moment after a send.
    @State private var started: String?
    @State private var startedToken = 0
    // Attachments (the attach menu in the open card's bottom row).
    @State private var choosingPhotos = false
    @State private var choosingFiles = false
    @State private var usingCamera = false
    /// Photos and files still being read (send waits for them).
    @State private var loadingAttachments = 0
    /// Why the last picked file wasn't added (too large, unreadable, over the limit).
    @State private var attachRefusal: String?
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
    private var folder: String? { mac.flatMap { creator.taskFolder(for: draft, on: $0.id) } }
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
        .onChange(of: creator.taskRefusal, initial: true) { _, why in
            if let why { failure = why }
        }
        // The Mac's agents, once the composer opens (each Mac its own; a switch reloads).
        .task(id: expanded ? mac?.id : nil) {
            guard expanded, mac != nil else { return }
            await loadCatalog()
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
                field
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
        .glassEffect(.regular.interactive(!expanded), in: shape)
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
        return mac.map { "New task on \(sameNames.displayName($0))" } ?? "New task"
    }

    /// The capsule's leading mark: the agent that would run the task, a check just after a start,
    /// a warning while a refused draft waits.
    private enum LeadingMark: Hashable { case started, failed, agent(String?) }

    private var leadingMarkKind: LeadingMark {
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
            attachMenu
            agentMenu
            effortMenu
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

    /// Attach: photos (library or the clipboard's) and files, sent with the first message.
    private var attachMenu: some View {
        Menu {
            Button("Photos & Videos", systemImage: "photo.on.rectangle") { choosingPhotos = true }
                .disabled(attaching.photosFull && attaching.filesFull)
                .accessibilityIdentifier("workspaces.inlineComposer.attach.photos")
            if CameraPicker.isAvailable {
                Button("Camera", systemImage: "camera") { usingCamera = true }
                    .disabled(attaching.photosFull)
                    .accessibilityIdentifier("workspaces.inlineComposer.attach.camera")
            } else {
                // Simulators and devices without a camera: say why instead of failing on tap.
                Button {} label: {
                    Label("Camera", systemImage: "camera")
                    Text("No camera on this device")
                }
                .disabled(true)
                .accessibilityIdentifier("workspaces.inlineComposer.attach.camera")
            }
            Button("Files", systemImage: "folder") { choosingFiles = true }
                .disabled(attaching.filesFull)
                .accessibilityIdentifier("workspaces.inlineComposer.attach.files")
            if UIPasteboard.general.hasImages {
                Button("Paste Image", systemImage: "doc.on.clipboard") {
                    // task-owner: the pasted images' encodes.
                    Task { await attaching.pastePhotos(loading: $loadingAttachments) }
                }
                .disabled(attaching.photosFull)
                .accessibilityIdentifier("workspaces.inlineComposer.attach.paste")
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(theme.colors.label2.color)
                .frame(width: Self.target, height: Self.target)
                .contentShape(.rect)
        }
        .menuOrder(.fixed)
        .disabled(sending)
        .accessibilityLabel("Attach")
        .accessibilityValue(attachmentSummary)
        .accessibilityIdentifier("workspaces.inlineComposer.attach")
    }

    private var attachmentSummary: String {
        [draft.images.count == 0 ? nil : "\(draft.images.count) photo\(draft.images.count == 1 ? "" : "s")",
         draft.files.count == 0 ? nil : "\(draft.files.count) file\(draft.files.count == 1 ? "" : "s")"]
            .compactMap { $0 }.joined(separator: ", ")
    }

    // MARK: Where it runs

    /// The Mac (when the team has several) and the folder, above the card.
    private var placeRow: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                if creator.taskMacs.count > 1, let mac {
                    Menu {
                        Picker("Mac", selection: Binding(get: { mac.id }, set: { creator.taskDraft.chooseMac($0) })) {
                            ForEach(creator.taskMacs) { option in
                                Text(sameNames.displayName(option)).tag(option.id)
                            }
                        }
                    } label: {
                        chip(sameNames.displayName(mac), systemImage: "laptopcomputer")
                    }
                    .accessibilityLabel("Mac, \(sameNames.displayName(mac))")
                    .accessibilityIdentifier("workspaces.inlineComposer.mac")
                }
                if let mac {
                    // The Mac's recent folders, and Browse Folders… for any other one: its Use This
                    // Folder button hands the folder back here (`MacFolderPrompts.choose`).
                    let recent = creator.taskFolders(on: mac.id)
                    let folders = (folder.map { recent.contains($0) ? [] : [$0] } ?? []) + recent
                    let browses = creator.folders.offersBrowsing(on: mac.id)
                    Menu {
                        if !folders.isEmpty {
                            Picker("Folder", selection: Binding(get: { folder ?? "" },
                                                                set: { creator.taskDraft.chooseFolder($0, on: mac.id) })) {
                                ForEach(folders, id: \.self) { path in
                                    Text(WorkspaceComposeButton.folderName(path)).tag(path)
                                }
                            }
                        }
                        if browses {
                            Divider()
                            Button("Browse Folders…", systemImage: "folder.badge.plus") {
                                creator.folders.browse(macID: mac.id, macName: sameNames.displayName(mac), choosing: true)
                            }
                            .accessibilityIdentifier("workspaces.inlineComposer.browseFolders")
                        }
                    } label: {
                        chip(folder.map(WorkspaceComposeButton.folderName) ?? "Choose a folder", systemImage: "folder")
                    }
                    .menuOrder(.fixed)
                    .disabled(folders.isEmpty && !browses)
                    .accessibilityLabel("Folder, \(folder.map(WorkspaceComposeButton.folderName) ?? "none")")
                    .accessibilityIdentifier("workspaces.inlineComposer.folder")
                }
                Button {
                    focused = false
                } label: {
                    chip(nil, systemImage: "chevron.down")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close composer")
                .accessibilityIdentifier("workspaces.inlineComposer.close")
            }
            .padding(.horizontal, 4)
        }
        .scrollIndicators(.hidden)
        .scrollClipDisabled()
    }

    /// The model the task runs, named as the Mac's model chip names it ("Opus 5.5"), with its
    /// agent's mark; a tap opens each agent's models. No capsule and no arrow: a menu row's own
    /// press highlight says it opens (Aziz, 2026-12-15).
    private var agentMenu: some View {
        Menu {
            switch phase {
            case .loaded(_, let catalog) where !catalog.harnesses.isEmpty:
                ForEach(catalog.harnesses) { harness in
                    harnessMenuItem(harness)
                }
            case .failed(_, let message):
                Text(message)
                Button("Try Again", systemImage: "arrow.clockwise") { Task { await loadCatalog() } }
            default:
                Text("Loading agents…")
            }
        } label: {
            HStack(spacing: 6) {
                if case .loading = phase {
                    CmuxSpinner(role: .inline)
                        .frame(width: 16, height: 16)
                } else if case .failed = phase {
                    Image(systemName: AgentChooser.errorSymbol)
                        .frame(width: 16, height: 16)
                } else {
                    AgentBrandMark(agent: agentFamily, size: 16, style: .brand)
                }
                Text(agentChipTitle)
                    .lineLimit(1)
            }
            .font(theme.type.chip)
            .foregroundStyle(theme.colors.label2.color)
            .padding(.horizontal, 4)
            .frame(minHeight: Self.target)
            .contentShape(.rect)
        }
        .menuOrder(.fixed)
        .accessibilityLabel("Model, \(agentChipTitle)")
        .accessibilityIdentifier("workspaces.inlineComposer.agent")
    }

    /// The effort the task runs at, right of the model (Aziz, 2026-12-15: "just have effort and make
    /// it next to the model, nothing else"): its level in a quieter ink than the model, no capsule
    /// and no arrow, as the model chip; a tap lists the model's levels. A model with no levels
    /// (Haiku) has none, and the row closes up.
    @ViewBuilder private var effortMenu: some View {
        if let harness = shownHarness {
            let efforts = harness.efforts(model: shownModelID)
            if !efforts.isEmpty, let current = shownEffort {
                let defaultLevel = harness.defaultEffort(model: shownModelID)
                let title = efforts.first { $0.id == current }?.name ?? AgentSettingChoice.name(for: current)
                Menu {
                    Picker("Effort", selection: Binding(get: { current }, set: { setEffort($0, harness) })) {
                        ForEach(efforts) { level in
                            // The model's own level says so.
                            Text(level.id == defaultLevel ? "\(level.name) (Default)" : level.name).tag(level.id)
                        }
                    }
                } label: {
                    Text(title)
                        .lineLimit(1)
                        .font(theme.type.chip)
                        .foregroundStyle(theme.colors.label3)
                        .padding(.horizontal, 4)
                        .frame(minHeight: Self.target)
                        .contentShape(.rect)
                }
                .menuOrder(.fixed)
                .disabled(sending)
                .accessibilityLabel("Effort, \(title)")
                .accessibilityIdentifier("workspaces.inlineComposer.effort")
            }
        }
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

    /// One agent in the model menu: a submenu of its models, the agent's name over the model it
    /// runs now; an agent that lists no models is one row.
    @ViewBuilder private func harnessMenuItem(_ harness: AgentHarnessChoice) -> some View {
        let models = harness.models.filter { $0.isCurrent || $0.id == shownModelID }
        let isShown = harness.id == shownHarness?.id
        if models.isEmpty {
            Button {
                pick(harness, model: nil)
            } label: {
                if isShown { Label(harness.name, systemImage: "checkmark") } else { Text(harness.name) }
                if let reason = harness.unavailableReason { Text(reason) }
            }
            .disabled(!harness.canStart)
        } else {
            Menu {
                ForEach(models) { model in
                    Button {
                        pick(harness, model: model.id)
                    } label: {
                        if isShown, model.id == shownModelID {
                            Label(model.displayName, systemImage: "checkmark")
                        } else {
                            Text(model.displayName)
                        }
                        if let reason = model.unavailableReason { Text(reason) }
                    }
                    .disabled(model.unavailableReason != nil)
                }
            } label: {
                // Two texts, no icon: iOS draws the second as the row's subtitle (a Label with an
                // icon drops it), the model this agent starts on.
                Text(harness.name)
                if let subtitle = harness.unavailableReason ?? startModel(harness)?.displayName { Text(subtitle) }
            }
            .disabled(!harness.canStart)
        }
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

    private func chip(_ title: String?, systemImage: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage)
                .font(.footnote.weight(.semibold))
            if let title {
                Text(title).lineLimit(1)
            }
        }
        .font(theme.type.chip)
        .foregroundStyle(theme.colors.label.color)
        .padding(.horizontal, title == nil ? 0 : 12)
        .frame(minWidth: Self.chipHeight + 4, minHeight: Self.chipHeight)
        .glassEffect(.regular.interactive(), in: .capsule)
        .contentShape(.capsule)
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

    private func loadCatalog() async {
        guard let mac else { return }
        if case .loaded(let id, _) = phase, id == mac.id { return }
        phase = .loading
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
            if case .failed(_, let message) = phase { fail(message) } else { fail("Couldn't load this Mac's agents. Try again.") }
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
        let made = creator.startTask(task)
        guard !made.isEmpty else {
            fail(creator.taskBlocker(task)?.message ?? "Couldn't start the task. Try again.")
            return
        }
        theme.haptics.impactLight()
        failure = nil
        // The keyboard goes first; `onChange(of: focused)` collapses the card on the next turn, so
        // the resign's input-view work never lands in the morph's first frame. Unfocused already
        // (a picker had the keyboard), it collapses now.
        if focused { focused = false } else { expanded = false }
        flashStarted(where_.map { "Started on \($0)" } ?? "Task started")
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
#endif
