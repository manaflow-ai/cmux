#if os(iOS)
import CmuxAgentBrands
import CmuxMobileArtifacts
import CmuxMobileDesign
import struct CmuxMobileModel.AgentHarnessChoice
import struct CmuxMobileModel.AgentNewChatChoices
import CmuxMobileRealtime
import CmuxMobileSupport
import CmuxMobileTransport
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// The composer picker's other agents (``AgentChatStore/harnessChoices``) and what a pick of one
/// does: before the first message it becomes the chat's agent; in a started chat it opens a new
/// chat on it (`opensNewChat`).
struct ChatAgentSwitch {
    var agents: [AgentHarnessChoice]
    var opensNewChat: Bool
    /// The agent's id and the model picked (nil: its own start model).
    var pick: @MainActor (_ harness: String, _ model: String?) -> Void
}

/// SPEC 4.3 composer for agent chat: glass card with a text row over a
/// controls row (`+` menu, model pill, voice mode, send/stop), attachment previews,
/// queue rows, slash-command suggestions, and the collapsed capsule (same placeholder as the field).
struct ChatComposer: View {
    let store: AgentChatStore
    @Binding var text: String
    @Binding var attachments: [AgentAttachment]
    /// The field's focus (the field is a UITextView, so this is a plain binding
    /// it follows both ways, not a `FocusState`).
    var focus: Binding<Bool>
    var collapsible: Bool
    /// Expand and focus as soon as the composer appears (Reply instead,
    /// which swaps the permission bar back to the composer).
    var expandOnAppear = false
    /// Replaces "Reply to <chat>" (e.g. while replying instead of a permission).
    var placeholderOverride: String?
    /// Sending answers the pending permission with a denial plus this message.
    var denyingPermission = false
    /// The cmux commands this chat offers (`/status`, `/fork`, `/continue`), listed before the
    /// agent's own, and what runs one when it is sent alone: nil when it ran, else the refusal
    /// shown over the composer (the draft stays). Empty: none offered.
    var cmuxCommands: [CmuxSlashCommand] = []
    var runCmuxCommand: (@MainActor (CmuxSlashCommand, String) async -> String?)?
    /// The Mac's other agents in the picker, and what picking one of their models does; nil: the
    /// picker lists the chat's own agent only.
    var agentSwitch: ChatAgentSwitch?
    /// Fork Conversation… in the picker's menu (the tab's destinations); nil: no row.
    var fork: (@MainActor () -> Void)?
    @State private var showPhotos = false
    /// What the + menu's rows do (`ChatPlusMenu`): kept for the composer's life.
    @State private var menuActions = ChatPlusMenuActions()
    private let voice = AgentVoiceLauncher.shared
    @State private var showFiles = false
    @State private var showCamera = false
    @State private var photoItems: [PhotosPickerItem] = []
    /// An attachment tapped before sending: previewed full screen.
    @State private var preview: FilePreviewRequest?
    @State private var sendCount = 0
    /// A prompt went to the agent: the transcript brings the reader to it, as the Mac's send does.
    @Environment(\.chatPromptSent) private var promptSent
    /// Where the draft is drawn, read as it is sent: the message flies from there (`ChatSendMotion`).
    @State private var fieldProbe = ChatComposerFieldProbe()
    /// A message that starts a turn was just sent and the chat does not show its turn as running
    /// yet (the store takes the shown turn in a main-actor turn later): the send button is Stop
    /// already (`shownPrimary`).
    @State private var sentAwaitsTurn = false
    @State private var planMode = false
    /// Accessibility sizes give the model pill its own row (`card`).
    @Environment(\.dynamicTypeSize) private var typeSize
    #if DEBUG
    @State private var ranOfflineSendDemo = false
    @State private var ranUploadDemo = false
    #endif
    /// Set by a tap on the collapsed capsule: the text field only exists
    /// when expanded, so focus can only move into it after it is built.
    @State private var expandRequested = false
    /// Accessibility sizes put a slash command's description under its name.
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorScheme) private var appearance
    /// The controls' glyphs grow with the text at accessibility sizes only (``ComposerGlyphs``).
    @ScaledMetric(relativeTo: .body) private var glyphScale: CGFloat = 1
    private var glyph: ComposerGlyphs { ComposerGlyphs(typeSize: dynamicTypeSize, scaled: glyphScale) }
    /// The capsule at rest: the controls' row (44 pt, more at large text sizes) plus its edges.
    private var restHeight: CGFloat { glyph.target + 2 * ChatComposerMetrics.edge }

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var hasContent: Bool { !trimmed.isEmpty || !attachments.isEmpty }
    private var collapsedTarget: Bool { collapsible && !focus.wrappedValue && !hasContent && !expandRequested }
    /// Follows `collapsedTarget` inside an explicit `.cmuxMobileSmooth` animation.
    /// Losing focus to the keyboard's dismissal changes the target in an
    /// update that carries no animation, and the capsule snapped shut while
    /// the transcript above it eased down (verify/keyboard.md).
    @State private var shownCollapsed: Bool?
    private var collapsed: Bool { shownCollapsed ?? collapsedTarget }
    /// `collapsible` as last placed: it flips when the chat's first turns come.
    @State private var placedCollapsible: Bool?

    var body: some View {
        // The list over the card, sized from the height the composer is offered (the bottom
        // stack's room less what shows over the composer, `BottomStackColumn`) and the card's
        // height alone (`ComposerSuggestionsLayout`). "@" is plain text: no list.
        ComposerSuggestionsLayout(spacing: 8) {
            if !slashMatches.isEmpty {
                slashSuggestions
                    // Grows from the card's top edge and fades, never moving through the card: a
                    // move from the bottom edge slid the list down behind the card, its rows showing
                    // through the glass as it went (Aziz's recording, 2026-12-17).
                    .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .bottom)))
            }
            card
        }
        .animation(.cmuxMobileSmooth.unlessReduceMotion, value: collapsed)
        // A list coming, going or changing its rows moves the stack's top on the composer's spring,
        // the one the transcript rides (`DrawnHeightReporter`). Typing gives no animation: the list
        // was drawn whole at once over the rows, which then rose to it over the spring (I36's
        // accessory row on a 16e, 2026-12-04).
        .animation(.cmuxMobileSmooth.unlessReduceMotion, value: slashMatches.count)
        .animation(.cmuxMobileSnappy.unlessReduceMotion, value: attachments)
        .filePreview($preview)
        // Photos and videos, as the Mac's composer takes both (a video goes with its frames).
        .lazyPhotosPicker(isPresented: $showPhotos, selection: $photoItems, maxSelectionCount: 10, matching: .any(of: [.images, .videos]))
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result {
                let (files, refused) = Self.readFiles(urls)
                attachments += files
                for file in files { readVideo(file) }
                if let refused { store.clientError = refused }
            }
        }
        .fullScreenCover(isPresented: $showCamera) {
            CameraPicker { image in
                if let data = image.jpegData(compressionQuality: 0.85) {
                    attachments.append(AgentAttachment(kind: .image, name: "Camera \(Date().formatted(date: .omitted, time: .shortened))", data: data))
                }
            }
            .ignoresSafeArea()
        }
        // Each attachment starts its upload as it is added; a removed one stops (``AttachmentUploads``).
        .onChange(of: attachments.map(\.id), initial: true) { _, _ in syncUploads() }
        .onChange(of: photoItems) { _, items in
            guard !items.isEmpty else { return }
            Task { await loadPhotos(items) }
        }
        .cmuxMobileSensoryFeedback(.impact(weight: .light), trigger: sendCount)
        .onChange(of: focus.wrappedValue) { _, focused in
            if focused { expandRequested = false }
        }
        .onAppear { if expandOnAppear { expand() } }
        // The sent message's turn runs: the button is the running turn's Stop from here on.
        .onChange(of: store.isRunningSteady) { _, running in if running, sentAwaitsTurn { sentAwaitsTurn = false } }
        #if DEBUG
        .task {
            let arguments = ProcessInfo.processInfo.arguments
            guard let index = arguments.firstIndex(of: "-cmux-mobile-demo"),
                  arguments.indices.contains(index + 1), arguments[index + 1] == "offline-send",
                  !ranOfflineSendDemo else { return }
            ranOfflineSendDemo = true
            text = "Run the tests and summarize the results."
            send(steer: false)
        }
        // `CMUX_MOBILE_DEMO_ATTACH` (captures of the upload chips): the plan's attachments, added
        // one after another as a person picking them would, each uploading as it lands.
        .task {
            guard !ranUploadDemo, let plan = DemoUploadPlan.fromEnvironment() else { return }
            ranUploadDemo = true
            try? await Task.sleep(for: .seconds(1))
            if let draft = ProcessInfo.processInfo.environment["CMUX_MOBILE_DEMO_ATTACH_TEXT"] { text = draft }
            for index in plan.kinds.indices {
                attachments.append(Self.demoAttachment(plan, index))
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        // `-cmux-mobile-composer-demo send-transition` (the What's New clip of T18's send motion):
        // a draft typed and deleted a letter at a time, so the send arrow comes and goes by itself.
        .task {
            let arguments = ProcessInfo.processInfo.arguments
            guard let index = arguments.firstIndex(of: "-cmux-mobile-composer-demo"),
                  arguments.indices.contains(index + 1), arguments[index + 1] == "send-transition" else { return }
            let draft = "Ship it"
            for _ in 0..<3 {
                try? await Task.sleep(for: .seconds(1.2))
                for count in 1...draft.count {
                    text = String(draft.prefix(count))
                    try? await Task.sleep(for: .milliseconds(140))
                }
                try? await Task.sleep(for: .seconds(1.2))
                for count in stride(from: draft.count - 1, through: 0, by: -1) {
                    text = String(draft.prefix(count))
                    try? await Task.sleep(for: .milliseconds(90))
                }
            }
        }
        #endif
        // A returned prompt the Mac turned out to have run: out of the composer again,
        // unless the person already changed it.
        .onChange(of: store.withdrawnDraft) { _, draft in
            guard let draft else { return }
            store.withdrawnDraft = nil
            if trimmed == draft.text.trimmingCharacters(in: .whitespacesAndNewlines) { text = "" }
            attachments.removeAll { own in draft.attachments.contains { $0.id == own.id } }
        }
        // A prompt that never reached the agent comes back to the composer, also when it came
        // back before the chat opened (New Task's task that never left the phone).
        .onChange(of: store.returnedDraft, initial: true) { _, draft in
            guard let draft else { return }
            store.returnedDraft = nil
            // Typed meanwhile: the returned text goes before it, never lost.
            text = trimmed.isEmpty ? draft.text : draft.text + "\n\n" + text
            attachments = draft.attachments + attachments.filter { own in !draft.attachments.contains { $0.id == own.id } }
        }
        #if DEBUG
        // The chat scroll bench counts the send button's changes while turns run (the Stop blink).
        .onChange(of: primaryState, initial: true) { _, state in ChatPerfSignal.event("chat.composerPrimary", "\(state)") }
        #endif
        // The flip is placed even when the target stays (focused or drafting as the history
        // came), so a later collapse by the person is not taken for the chat opening.
        .onChange(of: collapsible) { _, now in if !collapsedTarget { placedCollapsible = now } }
        .onChange(of: collapsedTarget, initial: true) { _, target in
            // A chat opening on its history (a replayed batch brought its first turns)
            // shows the collapsed composer at once, not the empty chat's composer collapsing.
            let onHistory = ChatStackStill.isOn ? store.openedOnHistory : store.lastChangeWasReplay
            var opened = onHistory && placedCollapsible == false && collapsible
            #if DEBUG
            // `CMUX_MOBILE_CHAT_BENCH_COMPOSER_SPRING=1`: the composer collapses on its spring at every open
            // (the bench, for what the stack's frames do to the rows beside a reload).
            if ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_BENCH_COMPOSER_SPRING"] == "1" { opened = false }
            ChatMotionLog.note("composer collapse target=\(target) shown=\(shownCollapsed.map { "\($0)" } ?? "nil") opened=\(opened) "
                + "placedCollapsible=\(placedCollapsible.map { "\($0)" } ?? "nil") collapsible=\(collapsible) newestIsReplay=\(store.lastChangeWasReplay) "
                + "openedOnHistory=\(store.openedOnHistory) replayEndedBy=\(store.replayEndedBy) stackStill=\(ChatStackStill.isOn)")
            #endif
            placedCollapsible = collapsible
            guard shownCollapsed != target else { return }
            if shownCollapsed == nil || opened {
                if opened { store.placeBottomStackInstantly = true }
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) { shownCollapsed = target }
            } else {
                withAnimation(.cmuxMobileSmooth.unlessReduceMotion) { shownCollapsed = target }
            }
        }
    }

    /// A copied image or file pasted into the field: attached as Photos or
    /// Files would attach it (`UIPasteboard.composerImages`).
    private func pasteAttachments() {
        let board = UIPasteboard.general
        if board.hasImages {
            let stamp = Date().formatted(date: .omitted, time: .shortened)
            for (index, image) in board.composerImages().enumerated() {
                let suffix = index > 0 ? " \(index + 1)" : ""
                attachments.append(AgentAttachment(kind: .image, name: "Pasted image \(stamp)\(suffix)", data: image.data))
            }
        } else if board.composerHoldsFileData {
            // A file copied in Files is its bytes on the pasteboard, not a path.
            let providers = board.itemProviders
            Task {
                let pasted = await ComposerPastedFiles.load(providers)
                attachments += pasted.files.map { file in
                    let image = file.type.conforms(to: .image) ? file.data.flatMap { UIImage(data: $0) } : nil
                    return AgentAttachment(kind: image == nil ? .file : .image, name: file.name,
                                           data: file.data, fileURL: file.fileURL, byteCount: file.byteCount)
                }
                if let name = pasted.unreadable.first { store.clientError = "Couldn't read \(name)." }
            }
        } else if let urls = board.urls?.filter(\.isFileURL), !urls.isEmpty {
            let (files, refused) = Self.readFiles(urls)
            attachments += files
            if let refused { store.clientError = refused }
        }
    }

    /// Bytes held in memory for a picked file up to this size (the prompt
    /// inlines small text files); larger files stream from their URL at send.
    static let inlineFileBytes = 256 << 10

    /// Picked files, and the reason when one can't be attached. Any size: a
    /// small file's bytes are read now (through the picker's security-scoped
    /// URL), a larger one keeps its URL, and each later reader reopens its
    /// scope (`ScopedFile`): the preview while it is open, the upload while it streams.
    static func readFiles(_ urls: [URL]) -> ([AgentAttachment], String?) {
        var files: [AgentAttachment] = []
        var refused: String?
        for url in urls {
            let access = ScopedFile(url).open()
            defer { access.close() }
            guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize else {
                refused = "Couldn't read \(url.lastPathComponent)."
                continue
            }
            // A video stays by its URL whatever its size: its frames are read from there.
            if size > inlineFileBytes || AgentVideo.isVideoName(url.lastPathComponent) {
                files.append(AgentAttachment(kind: .file, name: url.lastPathComponent, fileURL: url, byteCount: size))
                continue
            }
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
                refused = "Couldn't read \(url.lastPathComponent)."
                continue
            }
            files.append(AgentAttachment(kind: .file, name: url.lastPathComponent, data: data))
        }
        return (files, refused)
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !collapsed {
                if !attachments.isEmpty {
                    attachmentStrip
                }
                // Return starts a new line, the send button sends; a hardware
                // keyboard's Return sends, Shift-Return starts a new line.
                ChatComposerField(text: $text, placeholder: placeholder, isFocused: focus, onSend: sendFromKeyboard,
                                  onPasteAttachments: pasteAttachments, probe: fieldProbe)
                    // ChatGPT's draft line: its first baseline 34 pt under the card's top, the
                    // text 16 pt in (ChatComposerMetrics).
                    .padding(.horizontal, ChatComposerMetrics.textInset)
                    .padding(.top, ChatComposerMetrics.textTop)
                    .padding(.bottom, ChatComposerMetrics.textBottom)
                    .onAppear { if expandRequested { focus.wrappedValue = true } }
                // At accessibility sizes the pill takes a row of its own over the controls: beside
                // them it was cut to "Op…" and the context ring's "24%" was clipped (I35 audit).
                if pillOwnRow {
                    pickers
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8)
                        .padding(.bottom, 4)
                }
            }
            HStack(spacing: 8) {
                plusMenu
                // The Thumb palette style (Developer > Command Palette Style): the palette opens
                // from beside +, where the thumb already is, and draws its field over this one.
                if let openPalette = CommandPaletteEntry.shared.open {
                    Button { openPalette() } label: {
                        Image(systemName: "command")
                            .font(.system(size: glyph.plus - 1, weight: .regular))
                            .foregroundStyle(.primary)
                            .frame(width: glyph.target, height: glyph.target)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.cmuxPressFill)
                    .accessibilityLabel("Command Palette")
                    .accessibilityIdentifier("agentChat.composer.palette")
                }
                if collapsed {
                    // One placeholder: the collapsed capsule reads the same as the field it opens.
                    Text(placeholder)
                        .lineLimit(1)
                        // One line in the capsule: past AX1 the line outgrew the row and the capsule
                        // drew as a rounded rectangle; the field it opens keeps the full size.
                        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity, minHeight: glyph.target, alignment: .leading)
                        .contentShape(.rect)
                        .onTapGesture { expand() }
                        .accessibilityAddTraits(.isButton)
                        .accessibilityLabel(placeholder)
                        // The label is the chat's name, so tests find the capsule by this id.
                        .accessibilityIdentifier("agentChat.composer.collapsed")
                } else {
                    // The context meter is in Session Info (Aziz, 2026-12-17): the row is what a
                    // message goes with, and the controls that send it.
                    if hasPicker, !pillOwnRow { pickers }
                    Spacer(minLength: 0)
                }
                // Voice mode instead of a dictation mic (the keyboard's own mic still
                // dictates into the field): with no draft, the send circle is the voice
                // button (ChatGPT's composer); while the agent runs it sits beside Stop.
                // With voice mode hidden (UnfinishedFeature.voice, v1) an empty composer ends
                // with nothing: the send arrow comes with a draft, as ChatGPT's does. Both grow in
                // and fade, and shrink and fade out (`composerSendTransition`, T18): the voice
                // button and send cross-fade in the same trailing place.
                if shownPrimary == .empty || shownPrimary == .stop, voice.isAvailable {
                    voiceButton.composerSendTransition()
                }
                if shownPrimary != .empty { primaryButton.composerSendTransition() }
            }
            // The row makes room for the send button on the same spring, so the context ring
            // beside it glides rather than jumps; with Reduce Motion it moves at once and only
            // the button fades (its transition carries its own fade).
            .animation(ComposerSendMotion(reduceMotion: false).animation.unlessReduceMotion, value: sendSlot)
            // The controls' 44 pt targets 1 pt in from the card's edges: `+` and send centred
            // 23 pt from the side and the bottom, as in ChatGPT's composer (I60). At rest the
            // capsule is the 44 pt row plus 1 pt each side, 46 pt (CMUX-46: a true capsule, its
            // row keeping 44 pt targets and growing with Dynamic Type).
            .padding(.horizontal, ChatComposerMetrics.edge)
            .padding(.bottom, ChatComposerMetrics.edge)
            .padding(.top, collapsed ? ChatComposerMetrics.edge : 0)
        }
        .frame(minHeight: collapsed ? restHeight : ChatComposerMetrics.draftHeight, alignment: .bottom)
        // Its own height whatever it is offered: a min-height frame offered
        // less takes the offer, and the grown draft ran outside the rounded
        // card (user report 2026-11-12, the same rule as the terminal composer).
        .fixedSize(horizontal: false, vertical: true)
        // The card as drawn, for the trace that judges a send's frames (DEBUG, under the trace only).
        .chatSendTransitionMark(ChatSendTransitionMark.card)
        // At rest a true capsule at every text size: its row grows with Dynamic Type (`glyph`), so
        // the radius is half the grown row, not of the default one (a rounded rectangle at AX sizes).
        // One shape for both states, so the radius still eases between them.
        // Concentric with Send at rest and with a draft (Aziz, 2026-12-18, after ChatGPT's): the
        // corner is Send's circle radius plus its gap to the card's side and bottom, so the
        // circle's curve and the card's run parallel. That is half the rest height, so the
        // radius stays put as the capsule opens into the card and only the height moves.
        .glassEffect(.regular, in: .rect(cornerRadius: glyph.cardRadius, style: .continuous))
        // ChatGPT's widths: 24 pt from the screen's sides with the keyboard down, 12 pt with it up.
        .padding(.horizontal, ChatComposerMetrics.sideMargin(keyboardUp: focus.wrappedValue))
        .animation(.cmuxMobileSmooth.unlessReduceMotion, value: focus.wrappedValue)
    }

    private var placeholder: String {
        // A started chat is named by its title, never by the tab's title, which is the first
        // prompt until the chat is named (issue 51331).
        // A chat that has not started names the agent its first message starts, once another
        // agent was picked in its picker.
        placeholderOverride ?? (store.isNewChat ? "Ask \(switchedAgentName ?? store.summary.agentName)" : store.replyPlaceholder)
    }

    /// The agent picked in place of the tab's own before the first message, by the Mac's name.
    private var switchedAgentName: String? {
        guard let harness = store.newChatHarness, harness != store.summary.harness else { return nil }
        return store.harnessChoices.first { $0.id == harness }?.name ?? AgentSessionSummary.displayName(harness: harness)
    }

    /// Expands the capsule, then focuses the field once it exists.
    private func expand() {
        withAnimation(.cmuxMobileSmooth.unlessReduceMotion) { expandRequested = true }
        Task { @MainActor in
            await Task.yield()
            focus.wrappedValue = true
        }
    }

    // MARK: Controls

    /// Its own view, built again only when what it lists changes (`ChatPlusMenu`): the card
    /// redraws with every letter typed and with its other state (the queue, the running turn).
    /// Its rows' actions reach it through one object kept for the composer's life, never as new
    /// closures: a closure is a new value on every redraw, so the menu looked changed to SwiftUI
    /// and was built again (iOS 27 did not always let `.equatable()` stop that).
    private var plusMenu: some View {
        let actions = menuActions
        actions.camera = { showCamera = true }
        actions.photos = { showPhotos = true }
        actions.files = { showFiles = true }
        actions.command = { name in
            text = "/\(name) "
            focus.wrappedValue = true
        }
        return ChatPlusMenu(store: store, commands: commands, actions: actions)
            .equatable()
    }

    /// The agent offers a model, a mode or an effort to pick, or a chat that has not started is
    /// still reading them from its Mac (the picker shows it loads; Aziz, 2026-12-04: the picker
    /// showed only after the first message).
    private var hasPicker: Bool {
        store.newChatPickerLoading || store.currentModelID != nil || !store.models.isEmpty || !store.modes.isEmpty
            || store.effortOption?.options.isEmpty == false
    }

    /// The pickers on their own row: the field is open and the text is an accessibility size.
    private var pillOwnRow: Bool { !collapsed && hasPicker && typeSize.isAccessibilitySize }

    /// The model picker is there: a model or a mode to pick, or the Mac's list still loading.
    private var hasModelPicker: Bool {
        store.newChatPickerLoading || store.currentModelID != nil || !store.models.isEmpty || !store.modes.isEmpty
    }

    /// Model and effort, two pickers side by side, each its own icon and words (Aziz,
    /// 2026-12-17: "make the model and effort buttons separate menu pickers, not consolidated into
    /// one, and make sure they feel that way"). On their own row at accessibility sizes, the effort
    /// chip goes under the model's when the two don't fit side by side.
    @ViewBuilder private var pickers: some View {
        if pillOwnRow {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: ComposerChip.spacing) { pickerChips }
                VStack(alignment: .leading, spacing: 4) { pickerChips }
            }
        } else {
            HStack(spacing: ComposerChip.spacing) { pickerChips }
                // Ahead of the Spacer: at large text sizes the model's name truncates rather than
                // the chips being squeezed to nothing.
                .layoutPriority(1)
        }
    }

    @ViewBuilder private var pickerChips: some View {
        if hasModelPicker { pickerMenu }
        if !store.newChatPickerLoading, let effort = store.effortOption, !effort.options.isEmpty { effortMenu(effort) }
    }

    /// The model picker: one row per provider, each opening its models (Aziz, 2026-12-19: "have
    /// each provider be an arrow which opens into an additional menu with model selection", a
    /// checkmark on the provider whose model is selected and on that model). The chip names the model.
    private var pickerMenu: some View {
        Menu {
            if let agentSwitch, !store.models.isEmpty || store.currentModelID != nil,
               !AgentPickerList(agents: agentSwitch.agents, own: store.newChatHarness ?? store.summary.harness).isEmpty {
                currentModelRow
                ownProviderMenu
                otherAgentsSection(agentSwitch)
            } else {
                // No other agents to list: the chat's models are the menu itself.
                modelList
                if let agentSwitch { otherAgentsSection(agentSwitch) }
            }
            // An agent with modes and no models: its modes are what the chip picks.
            if store.models.isEmpty, store.currentModelID == nil, !store.modes.isEmpty { modeList }
        } label: {
            modelLabel
                // Loading: the chip's own shape, its words a placeholder bar until the Mac answers.
                .redacted(reason: store.newChatPickerLoading ? .placeholder : [])
                .modifier(ComposerChip(lineLimit: pillOwnRow ? 2 : 1))
        }
        .padding(.vertical, -5)
        // Source order (the chat's provider, then the others), not the reversed order of a menu
        // opened near the bottom of the screen.
        .menuOrder(.fixed)
        // Nothing to open until the Mac answered.
        .disabled(store.newChatPickerLoading)
        .accessibilityLabel(store.newChatPickerLoading || store.currentModelName != nil || store.currentModelID != nil ? "Model" : "Mode")
        .accessibilityValue(store.newChatPickerLoading ? Text("Loading")
            : Text([store.currentModelName ?? store.currentModelID, currentModeName]
                .compactMap { $0 }.joined(separator: ", ")))
        .accessibilityIdentifier("agentChat.composer.model")
    }

    /// The model in force, first in the menu with the system's own checkmark and its provider under
    /// it: the selection reads at a glance when the menu opens (Aziz, 2026-12-21: the badge on the
    /// provider's logo alone did not say clearly enough which model is selected).
    @ViewBuilder private var currentModelRow: some View {
        if let name = store.currentModelName ?? store.currentModelID {
            let family = AgentSenderIcon.family(store.newChatHarness ?? store.summary.harness) ?? (store.newChatHarness ?? store.summary.harness)
            let provider = AgentPickerList.title(family: family) ?? harnessName
            Section {
                Toggle(isOn: .constant(true)) {
                    Text(name)
                    Text(provider)
                }
                .accessibilityIdentifier("agentChat.composer.model.current")
            }
        }
    }

    /// The chat's own provider: its logo with a check (a submenu row has no checkmark of its own
    /// on iOS), the model in force under its name, and its models inside, that one checked.
    private var ownProviderMenu: some View {
        let family = AgentSenderIcon.family(store.newChatHarness ?? store.summary.harness) ?? (store.newChatHarness ?? store.summary.harness)
        // Named as the row it is when another chat's agent ("Claude Code", not "Claude").
        let title = AgentPickerList.title(family: family) ?? harnessName
        return Menu {
            modelRows
            ownOlderModels
        } label: {
            Label {
                Text(title)
                if let name = store.currentModelName ?? store.currentModelID { Text(name) }
            } icon: {
                if let mark = AgentPickerList.mark(family, dark: appearance == .dark, checked: true) {
                    mark
                } else {
                    Image(systemName: "checkmark")
                }
            }
        }
        .menuOrder(.fixed)
        .accessibilityLabel(Text("\(title), selected"))
        .accessibilityIdentifier("agentChat.composer.provider.own")
    }

    /// The chat's agent's older releases from the Mac's catalog, not already among its models: a
    /// submenu at the end of its models, the one in force checked.
    @ViewBuilder private var ownOlderModels: some View {
        let own = store.newChatHarness ?? store.summary.harness
        if let agent = agentSwitch?.agents.first(where: { $0.id == own }) {
            let older = AgentNewChatChoices.olderModels(of: agent).filter { model in !store.models.contains { $0.id == model.id } }
            if !older.isEmpty {
                Section {
                    Menu("Older Models") {
                        ForEach(older) { model in
                            checkButton(model.displayName, checked: model.id == store.currentModelID) { store.setModel(model.id) }
                        }
                    }
                    .menuOrder(.fixed)
                    .accessibilityIdentifier("agentChat.composer.olderModels")
                }
            }
        }
    }

    /// The model chip as the Mac's model chip draws it: the harness's mark and the model. A mode
    /// other than the agent's first (Plan, Full access) is a small symbol, not its name (issue
    /// 51331: "Opus 5.5 Bypass permissions Medium" read as one long run of words).
    private var modelLabel: some View {
        let hasModel = store.currentModelName != nil || store.currentModelID != nil
        return HStack(spacing: 6) {
            if let family = AgentSenderIcon.family(store.newChatHarness ?? store.summary.harness),
               AgentBrandCatalog.spec(forAgent: family) != nil {
                AgentBrandMark(agent: family, size: (15 * glyph.scale).rounded(), style: .brand)
                    .accessibilityHidden(true)
            }
            Text(store.currentModelName ?? store.currentModelID ?? currentModeName ?? "Model")
            if hasModel, let mode = store.currentModeID, mode != store.modes.first?.id, currentModeName != nil {
                Image(systemName: ACPMode.pillSymbol(mode))
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(ACPMode.isFullAccess(mode) ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                    .accessibilityHidden(true)
            }
        }
    }

    /// The effort picker: its own chip, the agent's levels checkable in one list.
    private func effortMenu(_ effort: ACPConfigOption) -> some View {
        Menu {
            // The agent may call it "Reasoning"; it is always Effort here.
            Section("Effort") {
                ForEach(effort.options, id: \.value) { option in
                    checkButton(option.name ?? option.value, checked: option.value == effort.currentValue) {
                        store.setConfig(effort.id, value: option.value)
                    }
                }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "gauge.with.dots.needle.67percent")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(currentEffortName ?? "Effort")
            }
            .modifier(ComposerChip(lineLimit: 1))
        }
        .padding(.vertical, -5)
        .fixedSize(horizontal: true, vertical: false)
        .menuOrder(.fixed)
        .accessibilityLabel("Effort")
        .accessibilityValue(Text(currentEffortName ?? ""))
        .accessibilityIdentifier("agentChat.composer.effort")
    }

    /// The harness the chat runs ("Claude", "Codex"): the model submenu's title, as on the Mac. A
    /// chat that has not started names the harness its first message starts (the tab may name none).
    private var harnessName: String {
        store.newChatHarness.map { AgentSessionSummary.displayName(harness: $0) } ?? store.summary.harnessDisplayName
    }

    /// The chat's models, the one in force checked. With no list (only a current model reported),
    /// that model alone, as a row that does nothing.
    @ViewBuilder private var modelList: some View {
        if store.models.isEmpty {
            if let name = store.currentModelName ?? store.currentModelID {
                Button {} label: { Text(name) }
                    .disabled(true)
            }
        } else {
            Section(harnessName) { modelRows }
        }
    }

    /// One checkable row per model of the chat. Toggles rather than an inline picker: an inline
    /// picker inside a menu section drops the section's header.
    @ViewBuilder private var modelRows: some View {
        if store.models.isEmpty, let name = store.currentModelName ?? store.currentModelID {
            checkButton(name, checked: true) {}
        }
        ForEach(store.models) { model in
            checkButton(model.name, checked: model.id == store.currentModelID) { store.setModel(model.id) }
                .accessibilityIdentifier("agentChat.composer.model.\(model.id)")
        }
    }

    /// The Mac's agents other than the chat's, in its order, as its own picker lists every harness
    /// (`ComposerPickers.tsx`): each a submenu of its models. One the Mac can't run now (its
    /// launcher's `unavailable`) shows disabled with the Mac's reason. Before the first message a
    /// pick makes it the chat's agent; in a started chat it opens a new chat on that agent, as the
    /// Mac's `chat.new {harness}` (a session keeps its agent).
    @ViewBuilder private func otherAgentsSection(_ agentSwitch: ChatAgentSwitch) -> some View {
        let list = AgentPickerList(agents: agentSwitch.agents, own: store.newChatHarness ?? store.summary.harness)
        ForEach(list.main) { row in otherAgentRow(row, agentSwitch) }
        if !list.more.isEmpty {
            Section {
                Menu {
                    ForEach(list.more) { row in otherAgentRow(row, agentSwitch) }
                } label: {
                    Label("More Agents", systemImage: "ellipsis.circle")
                }
                .menuOrder(.fixed)
                .accessibilityIdentifier("agentChat.composer.agent.more")
            }
        }
    }

    /// One agent: its mark and plain name. With models it opens them; one the Mac can't start now
    /// is disabled, its row naming the Mac's reason.
    @ViewBuilder private func otherAgentRow(_ row: AgentPickerList.Row, _ agentSwitch: ChatAgentSwitch) -> some View {
        let agent = row.agent
        let models = AgentNewChatChoices.models(of: agent)
        let mark = AgentPickerList.mark(agent.family.isEmpty ? agent.id : agent.family, dark: appearance == .dark)
        if let reason = agent.unavailableReason {
            // The Mac's words for why its launcher can't run now (acpmux `unavailable`): two texts,
            // no icon, so iOS draws the reason as the row's subtitle.
            Button {} label: {
                Text(row.title)
                Text(reason)
            }
            .disabled(true)
            .accessibilityIdentifier("agentChat.composer.agent.\(agent.id)")
        } else if models.isEmpty {
            Button { agentSwitch.pick(agent.id, nil) } label: { agentLabel(row.title, mark) }
                .accessibilityIdentifier("agentChat.composer.agent.\(agent.id)")
        } else {
            Menu {
                ForEach(models) { model in
                    Button(model.displayName) { agentSwitch.pick(agent.id, model.id) }
                }
                let older = AgentNewChatChoices.olderModels(of: agent).filter { model in !models.contains { $0.id == model.id } }
                if !older.isEmpty {
                    Section {
                        Menu("Older Models") {
                            ForEach(older) { model in
                                Button(model.displayName) { agentSwitch.pick(agent.id, model.id) }
                            }
                        }
                        .menuOrder(.fixed)
                    }
                }
            } label: {
                agentLabel(row.title, mark)
            }
            .menuOrder(.fixed)
            .accessibilityIdentifier("agentChat.composer.agent.\(agent.id)")
        }
    }

    @ViewBuilder private func agentLabel(_ title: String, _ mark: Image?) -> some View {
        if let mark {
            Label { Text(title) } icon: { mark }
        } else {
            Label(title, systemImage: "terminal")
        }
    }

    /// ACP `session/set_mode` over the link, for an agent whose only setting is its mode.
    private var modeList: some View {
        Section("Mode") {
            ForEach(store.modes) { mode in
                checkButton(mode.name, checked: mode.id == store.currentModeID) { store.setMode(mode.id) }
            }
        }
    }

    private var currentEffortName: String? {
        store.effortOption.flatMap { effort in
            effort.options.first { $0.value == effort.currentValue }.map { $0.name ?? $0.value }
        }
    }

    private var currentModeName: String? {
        store.modes.first { $0.id == store.currentModeID }?.name
    }

    /// A menu row checked when it is the value in force. A Toggle, not a Button with a checkmark
    /// image: iOS draws a menu Toggle's own checkmark at every text size, while it drops a row's
    /// image at accessibility sizes (the Effort submenu then showed no check at all). Choosing
    /// the checked row again changes nothing.
    private func checkButton(_ title: String, checked: Bool, action: @escaping () -> Void) -> some View {
        Toggle(title, isOn: Binding(get: { checked }, set: { on in if on { action() } }))
    }

    private enum PrimaryState { case empty, send, stop, queue, waiting }

    /// What the row's trailing controls are: the send button shown or not, and voice beside it.
    /// Changes of it animate the row (stop to queue is the same button, which animates its own fill).
    private var sendSlot: [Bool] {
        [shownPrimary != .empty, (shownPrimary == .empty || shownPrimary == .stop) && voice.isAvailable]
    }

    private var primaryState: PrimaryState {
        // Held through the gap between back-to-back turns: Stop does not come and go with each.
        if store.isRunningSteady { return hasContent && !uploadsHoldSend ? .queue : .stop }
        if uploadsHoldSend { return .waiting }
        return hasContent ? .send : .empty
    }

    /// An attachment is not on the Mac yet (on its way, failed or cancelled): Send waits, as
    /// ChatGPT's does, so a message never goes without its files.
    private var uploadsHoldSend: Bool { !attachments.isEmpty && store.uploads.blocksSend }

    /// Voice mode on this chat: the agent's words read aloud, the user's
    /// speech sent as prompts. On while it runs here; a tap ends it.
    private var voiceButton: some View {
        let source = AgentChatVoiceSource(store: store)
        let active = voice.isActive(source.voiceSourceID)
        return Button {
            voice.toggle(source)
        } label: {
            let style = ComposerVoiceStyle(primaryIsVisible: shownPrimary == .stop, active: active)
            Image(systemName: "waveform")
                .font(.system(size: style.isFilled ? 15 : 17, weight: style.isFilled ? .semibold : .regular))
                .foregroundStyle(active ? Color.cmuxMobileOnAccent : Color.primary)
                .symbolEffect(.variableColor.iterative, isActive: active)
                .frame(width: glyph.circle, height: glyph.circle)
                .cmuxMobilePressBackground(style.fillColor, in: .circle)
                .padding((glyph.target - glyph.circle) / 2)
                .contentShape(.circle)
        }
        .buttonStyle(.cmuxPressFillInLabel)
        .accessibilityLabel(active ? "End Voice Mode" : "Voice Mode")
        .accessibilityIdentifier("agentChat.composer.voice")
    }

    private var primaryButton: some View {
        let state = shownPrimary
        return Button {
            switch state {
            case .stop: store.cancel()
            // A message steers a running turn, as the Mac's Return does. It asks even before the
            // phone hears the turn start; acpmux steers only into a running turn, else runs it next.
            case .send, .queue: send(steer: true)
            case .empty, .waiting: break
            }
        } label: {
            // ChatGPT's send: a 13 x 15 pt arrow of 1.7 pt strokes on a 32 pt filled circle.
            // Waiting for uploads: the arrow stays, dimmed on the plain fill (ChatGPT's), so
            // nothing moves when the last upload lands and it lights up.
            let idle = state == .empty || state == .waiting
            Image(systemName: state == .stop ? "stop.fill" : "arrow.up")
                .font(.system(size: state == .stop ? glyph.stop : glyph.arrow,
                              weight: state == .stop ? .semibold : .medium))
                .foregroundStyle(idle ? Color(uiColor: .tertiaryLabel) : Color.cmuxMobileOnAccent)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: glyph.circle, height: glyph.circle)
                .cmuxMobilePressBackground(idle ? Color.cmuxMobileFill : Color.cmuxMobileAccent, in: .circle)
                // The circle as drawn, for the trace that judges a send's frames (DEBUG, under the trace only).
                .chatSendTransitionMark(ChatSendTransitionMark.sendButton)
                // A draft while the agent works: the arrow sends it into the turn, and the ring says
                // it goes to a running turn (Aziz, 2026-12-17, kept over a Stop beside Send).
                .overlay {
                    if state == .queue {
                        Circle().strokeBorder(.secondary, lineWidth: 2).padding(-4)
                    }
                }
                // 32 pt drawn, 44 pt to touch.
                .padding((glyph.target - glyph.circle) / 2)
                .contentShape(.circle)
        }
        .buttonStyle(.cmuxPressFillInLabel)
        .disabled(state == .empty || state == .waiting)
        .animation(.cmuxMobileSnap.unlessReduceMotion, value: state)
        .contextMenu {
            if state == .queue {
                Button("Queue (send after this turn)", systemImage: "text.line.last.and.arrowtriangle.forward") {
                    send(steer: CmuxMobilePreferences.steersMidTurn(queue: true))
                }
                Button("Steer Now (Interrupt)", systemImage: "arrow.uturn.right") { send(steer: true) }
            }
        }
        .accessibilityLabel(state == .stop ? "Stop" : "Send")
        .accessibilityIdentifier("agentChat.composer.send")
        .accessibilityValue(state == .waiting ? (store.uploads.isUploading ? Text("Waiting for attachments to upload")
                                                 : Text("An attachment didn't upload")) : Text(""))
    }

    /// A hardware Return: what the send button would do with a draft (never Stop).
    private func sendFromKeyboard() {
        switch primaryState {
        case .send, .queue: send(steer: true)
        case .stop, .empty, .waiting: break
        }
    }

    private func send(steer: Bool) {
        // A cmux command typed alone runs here, as on the Mac; it is never sent to the agent.
        // A cmux command is cmux's whether the menu offers it here or not (the Mac's
        // `composerCommand`): one it can't run now is refused, never sent to the agent.
        if let run = runCmuxCommand, let parsed = CmuxSlashCommand.parse(text) {
            let typed = text
            Task { @MainActor in
                if let refusal = await run(parsed.command, parsed.args) {
                    store.clientError = refusal
                } else if text == typed {
                    text = ""
                }
            }
            return
        }
        // Read before the field empties: where the message's text is drawn, and whether it starts a
        // turn (a message for a running turn steers it or waits in the queue).
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let origin = fieldProbe.textOrigin()
        let opensTurn = !store.isRunningSteady && store.turns.last?.status != .running
        // Uploads hold the send (the button is off meanwhile); a hardware Return can't slip past.
        guard !uploadsHoldSend else { return }
        let hadAttachments = !attachments.isEmpty
        let sentBefore = store.lastSent?.serial
        // Each file the composer uploaded goes as its link on the Mac, not uploaded again.
        let sending = attachments.map { attachment in
            var attachment = attachment
            if let path = store.uploads.path(attachment.id) { attachment.macPath = path }
            return attachment
        }
        store.send(prompt: text, attachments: sending, steer: steer, denyingPermission: denyingPermission)
        text = ""
        attachments = []
        sendCount += 1
        // The id of the message this call sent (nil: an empty draft sent nothing).
        let promptID = store.lastSent.flatMap { $0.serial != sentBefore ? $0.promptID : nil }
        promptSent.run(promptID.map {
            ChatSentPrompt(promptID: $0, text: trimmed, hasAttachments: hadAttachments, textOrigin: origin,
                           opensTurn: opensTurn, at: CACurrentMediaTime())
        })
        if promptID != nil, opensTurn { holdStopUntilTheTurnRuns() }
        if CmuxMobilePreferences.dismissKeyboardAfterSend() { focus.wrappedValue = false }
    }

    /// What the send button shows: `primaryState`, and Stop from the tap that sent a message
    /// which starts a turn until that turn runs.
    ///
    /// The field empties in the tap's update and the turn shows as running a main-actor turn
    /// later. In between `primaryState` is `.empty`, so the send button was taken out of the row
    /// and Stop put in as a new view a few milliseconds later, while the composer was collapsing
    /// under the keyboard going down: SwiftUI drew the new button from the row's leading edge and
    /// moved it to the trailing end over the collapse (a real Mac and iPhone, 2026-12-12: the
    /// circle over "Reply…" at the composer's left for 200 ms). Before messages showed at once
    /// the turn started after the collapse had ended, so the base never drew this. Held, the
    /// button is one view from the tap on: the arrow becomes the stop square where it is.
    private var shownPrimary: PrimaryState {
        let state = primaryState
        return state == .empty && sentAwaitsTurn ? .stop : state
    }

    private func holdStopUntilTheTurnRuns() {
        guard !store.isRunningSteady else { return }
        sentAwaitsTurn = true
        // A message no turn takes (refused, or come back to the composer) gets its button back.
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            sentAwaitsTurn = false
        }
    }

    // MARK: Attachments, queue, slash commands

    private var attachmentStrip: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(attachments) { attachment in
                    AttachmentThumb(attachment: attachment, upload: store.uploads.phase(attachment.id), open: {
                        preview = FilePreviewRequest(files: attachments.map(\.localFile), startingAt: attachment.id)
                    }, cancel: { store.uploads.cancel(attachment.id) }, retry: { store.uploads.retry(attachment.id) }) {
                        attachments.removeAll { $0.id == attachment.id }
                    }
                    .transition(.scale(scale: 0.8).combined(with: .opacity))
                }
            }
            .padding(.horizontal, ChatComposerMetrics.attachmentInset)
            .padding(.top, ChatComposerMetrics.attachmentInset)
        }
        .scrollIndicators(.hidden)
    }

    /// The cmux commands first, then the agent's, an agent command named as a cmux one left
    /// out (the Mac's `mergedCommands`: cmux's runs).
    private var commands: [ACPAvailableCommand] {
        let own = cmuxCommands.map { ACPAvailableCommand(name: $0.name, description: $0.summary, hint: $0.hint) }
        let names = Set(cmuxCommands.map(\.name))
        return own + store.availableCommands.filter { !names.contains($0.name.lowercased()) }
    }

    private var slashMatches: [ACPAvailableCommand] {
        guard text.hasPrefix("/"), !text.contains(" ") else { return [] }
        let query = text.dropFirst().lowercased()
        let commands = commands
        let prefix = commands.filter { $0.name.lowercased().hasPrefix(query) }
        return prefix.isEmpty ? commands.filter { $0.name.lowercased().contains(query) } : prefix
    }

    /// Every matching command, in a list as tall as its rows while they fit in the room over
    /// the composer card, scrolling past that (`ComposerSuggestionsLayout`).
    private var slashSuggestions: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(slashMatches) { command in
                    Button {
                        text = "/\(command.name) "
                    } label: {
                        slashRow(command)
                            .padding(.horizontal, 16)
                            .frame(minHeight: SlashSuggestionsBound.minRowHeight)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.cmuxPressFill)
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .clipShape(.rect(cornerRadius: 20, style: .continuous))
        .glassEffect(.regular, in: .rect(cornerRadius: 20, style: .continuous))
        .padding(.horizontal, 12)
        .layoutValue(key: CappedSuggestionList.self, value: true)
    }

    /// A command's name stays whole on one line (it shrinks before it would break), and its
    /// description gives way first: truncated beside the name, or under it at accessibility
    /// sizes, where "/status" broke into "sta-" and "tus" (I35 audit).
    @ViewBuilder
    private func slashRow(_ command: ACPAvailableCommand) -> some View {
        let name = Text("/\(command.name)").font(.body.monospaced())
            .lineLimit(1).minimumScaleFactor(0.5).layoutPriority(1)
        let description = Text(command.description).font(.footnote).foregroundStyle(.secondary)
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 2) {
                name
                description.lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 8)
        } else {
            HStack {
                name
                description.lineLimit(1)
                Spacer(minLength: 0)
            }
        }
    }

    /// A video file's frames, read off the main thread, put on its chip once read (a send before
    /// then sends the video as its link alone, as the Mac does after its wait).
    private func readVideo(_ attachment: AgentAttachment) {
        guard attachment.kind == .file, attachment.video == nil, AgentVideo.isVideoName(attachment.name),
              let url = attachment.fileURL else { return }
        Task { @MainActor in
            guard let video = await ComposerVideoReader.read(url),
                  let index = attachments.firstIndex(where: { $0.id == attachment.id }) else { return }
            attachments[index].video = video
        }
    }

    /// Starts the upload of each attachment just added (an image, a PDF that goes inline, or a
    /// file already on the Mac is ready at once), and stops the upload of each one removed.
    private func syncUploads() {
        let uploads = store.uploads
        uploads.keep(only: Set(attachments.map(\.id)))
        for attachment in attachments where uploads.phase(attachment.id) == nil {
            if uploads.uploader != nil, attachment.uploadsWhenAdded, let payload = attachment.uploadPayload {
                uploads.add(id: attachment.id, payload: payload, name: attachment.name)
            } else {
                uploads.markReady(attachment.id, path: attachment.macPath)
            }
        }
    }

    /// Each picked item shows at once as a waiting chip while Photos hands over its bytes (an
    /// iCloud original downloads first), then a video uploads and a photo is ready.
    private func loadPhotos(_ items: [PhotosPickerItem]) async {
        photoItems = []
        let placeholders = items.map { item in
            let isMovie = item.supportedContentTypes.contains { $0.conforms(to: .movie) }
            return (item, AgentAttachment(kind: isMovie ? .file : .image, name: isMovie ? "Video" : "Photo"), isMovie)
        }
        for (_, placeholder, _) in placeholders {
            store.uploads.prepare(id: placeholder.id)
            attachments.append(placeholder)
        }
        // Each read on its own: a large iCloud video does not hold back the photos after it.
        for (item, placeholder, isMovie) in placeholders {
            Task { @MainActor in
                if isMovie {
                    await loadMovie(item, into: placeholder.id)
                } else {
                    await loadPhoto(item, into: placeholder.id)
                }
            }
        }
    }

    private func loadMovie(_ item: PhotosPickerItem, into id: String) async {
        guard let movie = try? await item.loadTransferable(type: PickedMovie.self) else {
            dropPlaceholder(id, error: String(localized: "Couldn't read the video."))
            return
        }
        guard let index = attachments.firstIndex(where: { $0.id == id }) else { return }
        let size = (try? movie.url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
        attachments[index].name = movie.url.lastPathComponent
        attachments[index].fileURL = movie.url
        attachments[index].byteCount = size
        let attachment = attachments[index]
        if store.uploads.uploader != nil, let payload = attachment.uploadPayload {
            store.uploads.start(id: id, payload: payload, name: attachment.name)
        } else {
            store.uploads.markReady(id)
        }
        readVideo(attachment)
    }

    private func loadPhoto(_ item: PhotosPickerItem, into id: String) async {
        guard var data = try? await item.loadTransferable(type: Data.self) else {
            dropPlaceholder(id, error: String(localized: "Couldn't read the photo."))
            return
        }
        // HEIC and other formats agents do not accept go over as JPEG.
        if AgentAttachment(kind: .image, name: "Photo", data: data).imageMIMEType == nil,
           let jpeg = UIImage(data: data)?.jpegData(compressionQuality: 0.85) {
            data = jpeg
        }
        guard let index = attachments.firstIndex(where: { $0.id == id }) else { return }
        attachments[index].data = data
        // A photo goes inside the message: read is ready.
        store.uploads.markReady(id)
    }

    #if DEBUG
    static func demoAttachment(_ plan: DemoUploadPlan, _ index: Int) -> AgentAttachment {
        let name = plan.name(index)
        switch plan.kinds[index] {
        case .image:
            let hues: [UIColor] = [.systemOrange, .systemTeal, .systemPurple, .systemGreen]
            let image = UIGraphicsImageRenderer(size: CGSize(width: 168, height: 168)).image { context in
                hues[index % hues.count].setFill()
                context.fill(CGRect(x: 0, y: 0, width: 168, height: 168))
                UIColor.white.withAlphaComponent(0.35).setFill()
                context.cgContext.fillEllipse(in: CGRect(x: 40, y: 40, width: 88, height: 88))
            }
            return AgentAttachment(kind: .image, name: name, data: image.pngData())
        case .video, .file:
            let url = plan.file(name)
            return AgentAttachment(kind: .file, name: name, fileURL: url, byteCount: plan.bytes)
        }
    }
    #endif

    private func dropPlaceholder(_ id: String, error: String) {
        attachments.removeAll { $0.id == id }
        store.uploads.remove(id)
        store.clientError = error
    }
}

/// The agent chat composer's geometry, measured off ChatGPT's iPhone composer (I60: its empty,
/// typing and typed states on a 17 Pro Max, in points).
enum ChatComposerMetrics {
    /// Every control's touch target.
    static let target: CGFloat = 44
    /// The controls' targets sit this far in from the card's edges, so `+` and send are centred
    /// 23 pt from the side and the bottom.
    static let edge: CGFloat = 1
    /// The capsule at rest: the 44 pt row plus `edge` each side.
    static let restHeight: CGFloat = target + 2 * edge
    /// The card with a draft line: the line above the row.
    static let draftHeight: CGFloat = 92
    /// Thumbnails in the attachment strip sit this far in from the card's top and leading sides.
    static let attachmentInset: CGFloat = 12
    /// The draft's text: 16 pt in from the sides, its first baseline 34 pt under the card's top.
    static let textInset: CGFloat = 16
    static let textTop: CGFloat = 18
    static let textBottom: CGFloat = 8
    /// The `+` glyph's point size: an 18 pt cross of 2 pt bars.
    static let plusSize: CGFloat = 22
    /// Send's filled circle and its arrow (13 x 15 pt ink, medium weight); stop's square.
    static let sendCircle: CGFloat = 32
    static let arrowSize: CGFloat = 16
    static let stopSize: CGFloat = 13

    /// The card's distance from the screen's sides: 24 pt, 12 pt with the keyboard up.
    static func sideMargin(keyboardUp: Bool) -> CGFloat { keyboardUp ? 12 : 24 }
}

/// The composer controls' sizes at the person's text size: ChatGPT's measures
/// (``ChatComposerMetrics``) at the default size, growing with Dynamic Type up to 1.4 times.
/// Fixed, + and the send circle read as specks beside an accessibility size's draft, and the
/// targets stay at least 44 pt.
/// A picker on the composer's card (model, effort): plain words, no capsule and no chevron (Aziz,
/// 2026-12-18: "why do they have capsules and a bottom arrow, those are unnecessary"). Each is
/// its own icon and words (the brand mark, the gauge) with space between, in a 44 pt target.
struct ComposerChip: ViewModifier {
    let lineLimit: Int

    /// Space between the model and the effort picker: wide enough that the two read as two.
    static let spacing: CGFloat = 14

    func body(content: Content) -> some View {
        content
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.secondary)
            .lineLimit(lineLimit)
            .padding(.horizontal, 4)
            .frame(minHeight: 44)
            .contentShape(.rect)
    }
}

struct ComposerGlyphs {
    let circle: CGFloat
    let target: CGFloat
    let arrow: CGFloat
    let stop: CGFloat
    let plus: CGFloat
    /// The factor itself, for marks drawn beside text (the picker's brand mark).
    let scale: CGFloat

    /// The glyphs for a text size: the default ones up to the largest standard size, growing only
    /// at accessibility sizes. Aziz, 2026-12-19: "why did the composer bar become fatter?": with
    /// growth from every size above Large, a phone at a larger standard text size drew a 50 to 58
    /// pt capsule instead of the 46 pt one.
    init(typeSize: DynamicTypeSize, scaled: CGFloat) {
        self.init(scale: typeSize.isAccessibilitySize ? scaled : 1)
    }

    init(scale: CGFloat) {
        let factor = min(max(scale, 1), 1.4)
        self.scale = factor
        circle = (ChatComposerMetrics.sendCircle * factor).rounded()
        target = max(ChatComposerMetrics.target, circle + 12)
        arrow = (ChatComposerMetrics.arrowSize * factor).rounded()
        stop = (ChatComposerMetrics.stopSize * factor).rounded()
        plus = (ChatComposerMetrics.plusSize * factor).rounded()
    }

    /// Send's circle to the card's trailing and bottom edges: the same both ways, the spare
    /// target around the circle plus the row's inset.
    var sendGap: CGFloat { (target - circle) / 2 + ChatComposerMetrics.edge }
    /// The card's corner, concentric with Send's circle: its radius plus `sendGap`. Equal to half
    /// the resting capsule, so collapsed and drafted cards share one corner.
    var cardRadius: CGFloat { circle / 2 + sendGap }
    /// An attachment thumbnail's corner, concentric with the card corner it sits in.
    var attachmentRadius: CGFloat { max(cardRadius - ChatComposerMetrics.attachmentInset, 6) }
}

/// Messages waiting for the current turn to end, above the composer or the
/// permission bar (so a queued message stays visible when the bar takes the
/// composer's place). The X takes a message back into an empty composer; with a
/// draft there it asks first, and never replaces the draft.
struct QueuedPromptsView: View {
    let store: AgentChatStore
    @Binding var text: String
    /// The X on a message while the composer holds a draft: which one to confirm removing.
    @State private var confirmingRemoval: QueuedPrompt?
    /// Edit queued prompt: which one, and its text while editing.
    @State private var editing: QueuedPrompt?
    @State private var editText = ""
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(spacing: 4) {
            if store.queuePaused {
                pausedNote
            }
            ForEach(Array(store.queue.enumerated()), id: \.element.id) { index, item in
                row(item)
                    // The agent pane's queue actions (its wording), on a long press.
                    .contextMenu {
                        Button("Send now", systemImage: "arrow.up.circle") { store.sendQueuedNow(item.id) }
                        Button("Edit queued prompt", systemImage: "pencil") {
                            editText = item.text
                            editing = item
                        }
                        if store.queue.count > 1 {
                            Button("Move up", systemImage: "arrow.up") { store.moveQueued(item.id, by: -1) }
                                .disabled(index == 0)
                            Button("Move down", systemImage: "arrow.down") { store.moveQueued(item.id, by: 1) }
                                .disabled(index == store.queue.count - 1)
                        }
                        Button("Remove queued prompt", systemImage: "xmark", role: .destructive) { store.removeQueued(item.id) }
                    }
                    .accessibilityActions {
                        Button("Send now") { store.sendQueuedNow(item.id) }
                        Button("Edit queued prompt") {
                            editText = item.text
                            editing = item
                        }
                    }
            }
        }
        .padding(.horizontal, 20)
        .alert("Edit queued prompt", isPresented: Binding(get: { editing != nil }, set: { if !$0 { editing = nil } }),
               presenting: editing) { item in
            TextField("Message", text: $editText, axis: .vertical)
                // Prompts are code-like: no autocorrect, no capitals (full verify D5).
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            Button("Cancel", role: .cancel) {}
            Button("Save") { store.editQueued(item.id, text: editText) }
                .disabled(editText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .keyboardShortcut(.defaultAction)
        }
        // The X while a draft is in the composer: the draft stays, so the message is not
        // put back there; it is removed only on a choice here, and can be copied first.
        .confirmationDialog("Remove queued message?",
                            isPresented: Binding(get: { confirmingRemoval != nil }, set: { if !$0 { confirmingRemoval = nil } }),
                            titleVisibility: .visible, presenting: confirmingRemoval) { item in
            Button("Copy and Remove") {
                UIPasteboard.general.string = item.text
                store.removeQueued(item.id)
            }
            Button("Remove", role: .destructive) { store.removeQueued(item.id) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Your draft stays in the composer.")
        }
    }

    /// The Mac's note over a paused queue (ComposerQueue.tsx): why it waits, and Resume, which
    /// lets acpmux run the held messages (`_acpmux/queue_edit {op: resume}`).
    /// At an accessibility size the reason wraps in a rounded rect, as the queued rows under it do,
    /// and Resume goes under it: side by side at AX5 the reason read "Pause d aft…" and the button
    /// "Re-su-me", one syllable a line.
    private var pausedNote: some View {
        let large = typeSize.isAccessibilitySize
        let layout = large ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0)) : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            HStack(spacing: 8) {
                Image(systemName: "pause.circle.fill").font(.footnote).foregroundStyle(Color.cmuxMobileWarning)
                Text(store.queuePausedNote).font(.footnote.weight(.semibold)).lineLimit(large ? 4 : 2)
            }
            if !large { Spacer(minLength: 4) }
            Button("Resume", systemImage: "play.fill") { store.resumeQueue() }
                .font(.footnote.weight(.semibold))
                .lineLimit(1)
                .buttonStyle(.cmuxPressFill)
                .frame(minHeight: 44)
                .accessibilityIdentifier("chat.queue.resume")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, large ? 6 : 0)
        .frame(minHeight: 40)
        .glassEffect(.regular, in: large ? AnyShape(.rect(cornerRadius: 20, style: .continuous)) : AnyShape(.capsule))
        .accessibilityElement(children: .contain)
    }


    private func row(_ item: QueuedPrompt) -> some View {
        Group {
                HStack(spacing: 8) {
                    Image(systemName: "clock").font(.footnote).foregroundStyle(.secondary)
                    // Wraps at accessibility sizes: one line read "Then ru…" at AX5 (I35 audit).
                    Text(item.text).font(.subheadline).lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
                    Spacer()
                    Button {
                        if let restored = store.takeBackQueued(item.id, draft: text) {
                            text = restored
                        } else if store.queue.contains(where: { $0.id == item.id }) {
                            confirmingRemoval = item
                        }
                    } label: {
                        Image(systemName: "xmark").font(.footnote.weight(.semibold))
                            .frame(width: 44, height: 44)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.cmuxPressFill)
                    .padding(.trailing, -10)
                    .accessibilityLabel("Remove queued message")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, typeSize.isAccessibilitySize ? 6 : 0)
                // 40 pt at standard sizes (the 44 pt X overhangs it); as tall as its lines at
                // accessibility sizes, in a rounded card rather than a stretched capsule.
                .frame(minHeight: 40, maxHeight: typeSize.isAccessibilitySize ? nil : 40)
                .glassEffect(.regular, in: typeSize.isAccessibilitySize ? AnyShape(.rect(cornerRadius: 20, style: .continuous)) : AnyShape(.capsule))
        }
        .accessibilityIdentifier("chat.queued")
    }

}

/// 56 x 56 thumbnail (images) or a 56 h chip (files) with an X badge. A tap
/// opens it (`open`) full screen.
struct AttachmentThumb: View {
    let attachment: AgentAttachment
    /// Its upload to the Mac (``AttachmentUploads``): drawn over the thumbnail. nil: a sent
    /// attachment, or one that needs no upload.
    var upload: AttachmentUploadPhase?
    /// Opens the attachment's preview.
    var open: (() -> Void)?
    var cancel: () -> Void = {}
    var retry: () -> Void = {}
    /// nil: a sent attachment (no remove badge).
    var remove: (() -> Void)?

    init(attachment: AgentAttachment, upload: AttachmentUploadPhase? = nil, open: (() -> Void)? = nil,
         cancel: @escaping () -> Void = {}, retry: @escaping () -> Void = {}, remove: (() -> Void)? = nil) {
        self.attachment = attachment
        self.upload = upload
        self.open = open
        self.cancel = cancel
        self.retry = retry
        self.remove = remove
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Group {
                if attachment.kind == .image, let data = attachment.data, let image = UIImage(data: data) {
                    Image(uiImage: image).resizable().scaledToFill().frame(width: 56, height: 56)
                        .attachmentUpload(upload, cancel: cancel, retry: retry)
                } else if attachment.kind == .image {
                    LinearGradient(colors: [.orange, .pink], startPoint: .topLeading, endPoint: .bottomTrailing)
                        .overlay { Image(systemName: "photo").foregroundStyle(.white) }
                        .frame(width: 56, height: 56)
                        .attachmentUpload(upload, cancel: cancel, retry: retry)
                } else {
                    HStack(spacing: 8) {
                        // The ring sits over the icon, in a square the chip always had room for.
                        Image(systemName: AgentVideo.isVideoName(attachment.name) || attachment.name == "Video" ? "film"
                              : attachment.isPDF ? "doc.richtext" : "doc.text")
                            .font(.title3)
                            .frame(width: 32, height: 32)
                            .attachmentUpload(upload, cornerRadius: 8, blursContent: false, cancel: cancel, retry: retry)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(attachment.name).font(.footnote).lineLimit(1)
                            // One line in every phase: the chip's size never changes.
                            Text(AttachmentUploadText.detail(upload, byteCount: attachment.byteCount ?? attachment.data?.count) ?? " ")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(upload.map { if case .failed = $0 { true } else { false } } == true
                                                 ? AnyShapeStyle(Color.red) : AnyShapeStyle(.secondary))
                                .lineLimit(1)
                                .contentTransition(.numericText())
                        }
                        .frame(maxWidth: 110, alignment: .leading)
                    }
                    // At the largest text sizes the name and size stopped at AX1 and the chip grew
                    // to hold them: at 56 pt they were cut through ("buil…" over half a "393").
                    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .frame(minHeight: 56)
                    .background(Color.cmuxMobileFill)
                }
            }
            // Concentric with the card's corner it sits in (`ComposerGlyphs.attachmentRadius`).
            .clipShape(.rect(cornerRadius: ComposerGlyphs(scale: 1).attachmentRadius, style: .continuous))
            .contentShape(.rect(cornerRadius: ComposerGlyphs(scale: 1).attachmentRadius, style: .continuous))
            .onTapGesture { open?() }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Text(attachment.kind == .image ? "Image, \(attachment.name)" : attachment.name))
            .accessibilityAddTraits(open == nil ? [] : .isButton)
            .accessibilityHint(open == nil ? "" : "Opens a preview")
            .attachmentUploadAccessibility(upload, cancel: cancel, retry: retry)
            .accessibilityIdentifier("attachment.thumb")
            if let remove {
                Button(action: remove) {
                    // Opaque, ringed badge (as in Messages): readable over any thumbnail.
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 22, height: 22)
                        .cmuxMobilePressBackground(Color(white: 0.18), in: .circle)
                        .overlay(Circle().strokeBorder(Color(uiColor: .systemBackground), lineWidth: 1.5))
                        .frame(width: 44, height: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.cmuxPressFillInLabel)
                .offset(x: 17, y: -17)
                .accessibilityLabel("Remove attachment")
            }
        }
        .padding(.top, 6)
        .padding(.trailing, 6)
    }
}
#if DEBUG
/// How many times the chat composer's + menu was built (`ChatPlusMenuStableTests`).
@MainActor enum ChatPlusMenuProbe {
    /// Per chat (its store), so another chat on screen in the same test run never counts.
    static var builds: [ObjectIdentifier: Int] = [:]
}
#endif

/// What the + menu's rows do, in the composer. One instance for the composer's life (its
/// `@State`), its closures set again on each redraw to the composer's current ones: every field of
/// `ChatPlusMenu` is then the same value from one redraw to the next.
@MainActor final class ChatPlusMenuActions {
    var camera: @MainActor () -> Void = {}
    var photos: @MainActor () -> Void = {}
    var files: @MainActor () -> Void = {}
    /// A command picked: its name goes into the draft.
    var command: @MainActor (String) -> Void = { _ in }
}

/// The chat composer's + menu: what a message can carry (Photos, Camera, Files) and the commands
/// it can start with. The mode lives in one place, the picker beside + (``ChatComposer``'s
/// `pickerMenu`), which names it on its pill; + used to repeat it as Plan Mode and Permission Mode.
/// Equal to another for the same chat and commands, so the card's redraws (each letter typed,
/// the queue, the running turn, a mode switch) leave it as it is: a menu rebuilt while it is
/// open drops the finger's highlight and the tap with it.
struct ChatPlusMenu: View, Equatable {
    let store: AgentChatStore
    let commands: [ACPAvailableCommand]
    /// The composer's one actions object (the same instance on every redraw).
    let actions: ChatPlusMenuActions
    @ScaledMetric(relativeTo: .body) private var glyphScale: CGFloat = 1
    private var glyph: ComposerGlyphs { ComposerGlyphs(scale: glyphScale) }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.store === rhs.store && lhs.actions === rhs.actions && lhs.commands == rhs.commands
    }

    var body: some View {
        #if DEBUG
        ChatPlusMenuProbe.builds[ObjectIdentifier(store), default: 0] += 1
        #endif
        return Menu {
            // What + adds to the message, nearest the thumb first (a menu opened near the bottom
            // of the screen lists its rows from the bottom up): Photos, Camera, Files.
            Section {
                Button("Photos", systemImage: "photo.on.rectangle") { actions.photos() }
                // Always listed: a device without a camera (a simulator) shows it off, saying why.
                Button { actions.camera() } label: {
                    Label {
                        Text("Camera")
                        if !CameraPicker.isAvailable { Text("No camera on this device") }
                    } icon: {
                        Image(systemName: "camera")
                    }
                }
                .disabled(!CameraPicker.isAvailable)
                Button("Files", systemImage: "paperclip") { actions.files() }
            }
            Section {
                if !commands.isEmpty {
                    Menu {
                        ForEach(commands) { command in
                            Button {
                                actions.command(command.name)
                            } label: {
                                Text("/\(command.name)")
                                Text(command.description)
                            }
                        }
                    } label: {
                        Label("Commands", systemImage: "slash.circle")
                    }
                }
            }
        } label: {
            // ChatGPT's `+`: an 18 pt cross of 2 pt bars on the card, no circle behind it.
            Image(systemName: "plus")
                .font(.system(size: glyph.plus, weight: .regular))
                .foregroundStyle(.primary)
                .frame(width: glyph.target, height: glyph.target)
                .contentShape(.rect)
        }
        .accessibilityLabel("Add")
    }
}

/// UIImagePickerController's camera (SwiftUI has no camera picker).
struct CameraPicker: UIViewControllerRepresentable {
    static var isAvailable: Bool { UIImagePickerController.isSourceTypeAvailable(.camera) }

    let onImage: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: CameraPicker
        init(_ parent: CameraPicker) { self.parent = parent }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let image = info[.originalImage] as? UIImage { parent.onImage(image) }
            parent.dismiss()
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { parent.dismiss() }
    }
}
extension ComposerVoiceStyle {
    var fillColor: Color {
        switch fill {
        case .accent: .cmuxMobileAccent
        case .neutral: .cmuxMobileFill
        case .plain: .clear
        }
    }
}

/// What the chat does once the composer sends a prompt (`AgentChatBottomStack` sets it): a reader
/// scrolled up is brought to the prompt (I57; the Mac's `scrollToBottomOnSend`).
struct ChatPromptSentAction {
    /// The message as the composer sent it; nil when nothing went (an empty draft).
    let run: @MainActor (ChatSentPrompt?) -> Void
}

extension EnvironmentValues {
    @Entry var chatPromptSent = ChatPromptSentAction(run: { _ in })
}
#endif
