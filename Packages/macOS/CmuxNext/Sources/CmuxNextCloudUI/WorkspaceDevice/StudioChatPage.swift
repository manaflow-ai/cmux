import AppKit
import CmuxNextCompat
import CmuxNextPages
import CmuxNextSettings
import CmuxNextWakeups
import CmuxNextDesign

/// A real text responder from the first click. Marked text, undo, selection
/// and any user shortcuts stay with AppKit. No web process is needed to type.
final class StudioComposer: NSTextView {
    var enter: (() -> Void)?
    override func keyDown(with event: NSEvent) {
        if [36,76].contains(event.keyCode), !hasMarkedText(),
           event.modifierFlags.intersection([.shift,.option,.control]).isEmpty {
            enter?()
            return
        }
        super.keyDown(with:event)
    }
    override func paste(_ sender: Any?) { pasteAsPlainText(sender) }
}

final class StudioChatPage: StudioPage, NSTextViewDelegate {
    private let header = NSTextField(labelWithString:"")
    private let heading = NSTextField(labelWithString:"What should we work on?")
    private let subheading = NSTextField(labelWithString:"Your message stays on this Mac until you send it.")
    private let terminal = NSButton()
    private let browser = NSButton()
    private let options = NSButton()
    private let input = StudioComposer()
    private let composer = NSView()
    private let scroll = NSScrollView()
    private let placeholder = NSTextField(labelWithString:"Ask Codex to build, fix, or explain something…")
    private let agent = NSPopUpButton()
    private let settings = NSButton()
    private let submit = NSButton()
    private let hint = NSTextField(labelWithString:"")
    private var decision = NSStackView()
    private let transcript = StudioTranscript()
    private var controls = [NSView]()
    private var resolution = ""
    private var answering = false
    private var watching = false
    private let paint = DemandTimer(owner: "workspaceDevice.chat")
    private var reactPage: PageWebView?
    private var reactProvider: StudioReactPageProvider?
    private var bodyHeight: CGFloat = 78
    private var empty = true
    private var shownDraft: String?
    override var focusTarget: NSView { reactPage ?? input }

    override init(work: String, tab: String, device: StudioDevice) {
        super.init(work:work, tab:tab, device:device)
        let reactProvider = StudioReactPageProvider(
            snapshot: { [weak self] in self?.reactSnapshot() ?? .object([:]) },
            onDraft: { [weak self] text in self?.reactDraft(text) },
            onSubmit: { [weak self] in self?.reactSubmit() },
            onCancel: { [weak self] in self?.reactCancel() },
            onRetry: { [weak self] in self?.reactRetry() },
            onAnswer: { [weak self] id, text in self?.reactAnswer(id: id, text: text) },
            onAgent: { [weak self] title in self?.reactAgent(title) },
            onModel: { [weak self] in self?.setModel() },
            onTerminal: { [weak self] in self?.openTerminal() },
            onBrowser: { [weak self] in self?.openBrowser() },
            onOptions: { [weak self] in self?.showOptions() }
        )
        self.reactProvider = reactProvider
        self.reactPage = PageWebView(
            descriptor: .cloudStudio,
            routes: [PageRoute(prefix: "cmux.cloudStudio.", provider: reactProvider)],
            options: .standard
        )
        for child in [header, heading, subheading, terminal, browser, options, transcript, composer, hint, decision] as [NSView] { addSubview(child) }
        for child in [scroll, placeholder, agent, settings, submit] as [NSView] { composer.addSubview(child) }
        heading.font = .systemFont(ofSize: TypeScale.heading, weight: TypeScale.emphasis)
        header.font = .systemFont(ofSize: TypeScale.detail, weight: TypeScale.emphasis)
        subheading.font = .systemFont(ofSize: TypeScale.body)
        placeholder.font = .systemFont(ofSize: TypeScale.body)
        for label in [header, subheading, placeholder, hint] {
            label.textColor = .secondaryLabelColor
            label.lineBreakMode = .byTruncatingTail
        }
        hint.font = .systemFont(ofSize: TypeScale.caption)
        heading.lineBreakMode = .byTruncatingTail
        for (button, name, icon, action) in [
            (terminal, "Open a terminal here", "terminal", #selector(openTerminal)),
            (browser, "Open a workspace port", "globe", #selector(openBrowser)),
            (options, "Cloud workspace options", "ellipsis.circle", #selector(showOptions)),
            (settings, "Model and permissions", "slider.horizontal.3", #selector(setModel)),
            (submit, "Send message", "arrow.up.circle.fill", #selector(send))
        ] {
            button.title = ""
            button.image = NSImage(systemSymbolName:icon, accessibilityDescription:name)
            button.toolTip = name
            button.isBordered = false
            button.target = self
            button.action = action
            button.imageScaling = .scaleProportionallyUpOrDown
        }
        submit.contentTintColor = .controlAccentColor
        submit.symbolConfiguration = .init(pointSize: TypeScale.heading, weight: TypeScale.emphasis)
        composer.wantsLayer = true
        composer.layer?.cornerRadius = 15
        composer.layer?.cornerCurve = .continuous
        composer.layer?.borderWidth = 1
        composer.autoresizesSubviews = false
        updateColors()
        input.delegate = self
        input.isRichText = false
        input.isAutomaticQuoteSubstitutionEnabled = false
        input.isAutomaticDashSubstitutionEnabled = false
        input.isAutomaticTextReplacementEnabled = false
        input.isContinuousSpellCheckingEnabled = false
        // undo-safe: all programmatic edits use replaceAllTextUndoably(_:).
        input.allowsUndo = true
        input.font = .systemFont(ofSize: TypeScale.body)
        input.drawsBackground = false
        input.textContainerInset = NSSize(width:0,height:2)
        input.isVerticallyResizable = true
        input.isHorizontallyResizable = false
        input.minSize = .zero
        input.maxSize = NSSize(width:CGFloat.greatestFiniteMagnitude,height:CGFloat.greatestFiniteMagnitude)
        input.autoresizingMask = [.width]
        input.textContainer?.widthTracksTextView = true
        input.textContainer?.containerSize = NSSize(width:400,height:CGFloat.greatestFiniteMagnitude)
        input.setAccessibilityLabel("Message")
        input.enter = { [weak self] in self?.enter() }
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = input
        agent.addItems(withTitles:StudioAgent.allCases.map(\.title))
        agent.bezelStyle = .accessoryBarAction
        agent.controlSize = .small
        agent.target = self
        agent.action = #selector(selectAgent)
        agent.setAccessibilityLabel("Agent")
        decision.orientation = .horizontal
        decision.spacing = 6
        decision.distribution = .fillProportionally
        transcript.action = { [weak self] event in self?.activate(event) }
        if let reactPage {
            addSubview(reactPage)
            for child in [header, heading, subheading, terminal, browser, options, transcript, composer, hint, decision] as [NSView] {
                child.isHidden = true
            }
        }
        refresh()
    }

    required init?(coder: NSCoder) { nil }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); updateColors() }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            composer.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.045).cgColor
            composer.layer?.borderColor = NSColor.separatorColor.cgColor
        }
    }

    override func find(_ action: NSTextFinder.Action) { transcript.find(action) }

    override func connect() {
        guard visible, let device, device.online, !watching else { return }
        watching = true
        device.watch(id)
        if device.tab(id)?.pending != nil { device.reconcile(id) }
    }
    override func suspend() {
        if watching, device?.online == true, device?.tab(id)?.sent == true {
            device?.request("unwatch",work:work,tab:id)
        }
        watching = false
        paint.cancel()
    }
    override func disconnect() {
        watching = false
        if device?.link == .signin || device?.link == .recovery { transcript.reset() }
    }

    override func layout() {
        super.layout()
        if let reactPage {
            reactPage.frame = bounds
            return
        }
        let inset: CGFloat = bounds.width < 450 ? 12 : 26
        let width = max(60,min(740,bounds.width - 2 * inset))
        let x = max(0,(bounds.width - width) / 2)
        header.frame = NSRect(x:16,y:11,width:max(0,bounds.width - 136),height:20)
        for (i, item) in [options,browser,terminal].enumerated() {
            item.frame = NSRect(x:bounds.width - CGFloat(37 + i * 32),y:9,width:22,height:22)
        }
        let ask: CGFloat = decision.isHidden ? 0 : 36
        let bottom = bounds.height - 40 - bodyHeight - 56
        let centered = empty && bounds.height > 360
        let y = max(44, centered ? min(bottom, bounds.height * 0.43) : bottom)
        heading.isHidden = !centered
        subheading.isHidden = !centered
        heading.frame = NSRect(x:x+1,y:y-83,width:width-2,height:36)
        subheading.frame = NSRect(x:x+2,y:y-46,width:width-4,height:23)
        decision.frame = NSRect(x:x,y:y-ask,width:width,height:ask)
        transcript.frame = NSRect(x:x, y:43, width:width, height:max(0,y-53-ask))
        composer.frame = NSRect(x:x,y:y,width:width,height:bodyHeight+56)
        scroll.frame = NSRect(x:11,y:43,width:max(1,width-22),height:bodyHeight)
        let available = scroll.contentSize.width
        if abs(input.frame.width - available) > 0.5 || input.frame.height < bodyHeight {
            input.setFrameSize(NSSize(width:available,height:max(bodyHeight,input.frame.height)))
        }
        placeholder.frame = NSRect(x:16,y:bodyHeight+20,width:max(0,width-30),height:21)
        agent.frame = NSRect(x:11,y:9,width:min(134,max(48,width-105)),height:25)
        settings.frame = NSRect(x:agent.frame.maxX + 8,y:12,width:19,height:19)
        submit.frame = NSRect(x:width - 41,y:8,width:30,height:30)
        hint.frame = NSRect(x:x+3,y:composer.frame.maxY+8,width:width-6,height:19)
    }

    func textDidChange(_ notification: Notification) {
        guard notification.object as? NSTextView === input, !input.hasMarkedText() else { return }
        shownDraft = input.string
        device?.update(id) { $0.draft = input.string }
        device?.warm()
        updateHeight()
        updateControls()
    }

    private func updateHeight() {
        guard let manager = input.layoutManager, let container = input.textContainer else { return }
        manager.ensureLayout(for:container)
        let height = min(200,max(empty ? 78 : 52,ceil(manager.usedRect(for:container).height)+9))
        if height != bodyHeight { bodyHeight = height; needsLayout = true }
    }

    override func refresh() {
        guard let device, let tab = device.tab(id) else { return }
        if reactPage != nil {
            reactProvider?.publish()
            return
        }
        if shownDraft != tab.draft, !input.hasMarkedText() {
            shownDraft = tab.draft
            if input.string != tab.draft { input.replaceAllTextUndoably(tab.draft); input.setSelectedRange(NSRange(location:(tab.draft as NSString).length,length:0)) }
        }
        let log = device.history.log(id)
        let next = log.rows.isEmpty && tab.pending == nil && !tab.sent
        if empty != next { empty = next; needsLayout = true }
        let workspace = device.history.names[work] ?? device.layout.works.first { $0.id == work }?.name ?? ""
        header.stringValue = workspace.isEmpty ? "Cloud" : "Cloud  /  " + workspace
        updateControls()
        updateQuestion(log:log)
        updateHeight()
        paint.scheduleIfIdle(after: .milliseconds(25)) { @MainActor [weak self] in
            guard let self, let device = self.device, self.visible else { return }
            self.transcript.render(log:device.history.log(self.id), pending:device.tab(self.id)?.pending,
                                   agent:device.tab(self.id)?.agent.title ?? "Agent")
        }
    }

    private func updateControls() {
        guard let device, let tab = device.tab(id) else { return }
        let thread = device.history.threads[id]
        let retry = device.history.retryable.contains(id)
        let running = thread?.busy == true || tab.pending != nil && !retry
        agent.selectItem(withTitle:tab.agent.title)
        agent.isEnabled = !tab.sent && tab.pending == nil
        settings.isEnabled = !running
        placeholder.stringValue = "Message \(tab.agent.title)…"
        placeholder.isHidden = !input.string.isEmpty
        let help = device.history.problems[id] ?? ""
        let text: String
        if !device.warning.isEmpty { text = device.warning }
        else if !device.online { text = device.detail.isEmpty ? "Draft on this Mac" : device.detail }
        else if !help.isEmpty { text = help }
        else if !device.pressure.isEmpty { text = device.pressure }
        else if let thread, thread.busy { text = thread.state == "waiting" ? "Waiting for your response" : thread.state == "stopping" ? "Stopping…" : "Working…" }
        else if tab.pending != nil { text = "Sending…" }
        else { text = [tab.model, tab.effort.capitalized, "Return to send", "Shift-Return for a new line"].filter { !$0.isEmpty }.joined(separator:"  ·  ") }
        hint.stringValue = text
        hint.toolTip = text
        let symbol = !device.online ? (device.link == .signin ? "person.crop.circle" : "arrow.clockwise.circle") :
            retry ? "arrow.clockwise.circle.fill" : running ? "stop.circle.fill" : "arrow.up.circle.fill"
        let label = !device.online ? (device.link == .signin ? "Sign in with cmux" : "Reconnect") : retry ? "Retry message" : running ? "Stop" : "Send message"
        if submit.toolTip != label || submit.image == nil {
            submit.image = NSImage(systemSymbolName:symbol, accessibilityDescription:label)
            submit.toolTip = label
        }
        submit.isEnabled = !device.online || running || retry || !input.string.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty
    }

    private func enter() {
        guard let device, let tab = device.tab(id), tab.pending == nil, device.history.threads[id]?.busy != true else { return }
        if device.online { device.submit(id) } else { device.reconnect() }
    }

    @objc private func send() {
        guard let device, let tab = device.tab(id) else { return }
        if !device.online { return device.reconnect() }
        if device.history.retryable.contains(id) { return device.deliver(id) }
        if tab.pending != nil || device.history.threads[id]?.busy == true { return device.cancel(id) }
        enter()
    }
    @objc private func selectAgent() {
        guard StudioAgent.allCases.indices.contains(agent.indexOfSelectedItem) else { return }
        let value = StudioAgent.allCases[agent.indexOfSelectedItem]
        device?.update(id) { $0.agent = value; $0.model = ""; $0.effort = ""; $0.mode = "" }
        refresh()
    }
    @objc private func openTerminal() { if let pane { device?.add(.terminal,in:pane,split:.right) } }
    @objc private func openBrowser() { if let pane { device?.add(.browser,in:pane) } }
    @objc private func showOptions() { device?.machineMenu().popUp(positioning:nil,at:NSPoint(x:0,y:options.bounds.height),in:options) }
    private func activate(_ event: StudioTranscript.Action) {
        switch event {
        case .previous: if let log = device?.history.log(id) { device?.watch(id, before:log.first) }
        case .terminal: openTerminal()
        case .url(let url):
            if Self.localURL(url), let pane { device?.add(.browser,in:pane,url:url.absoluteString) }
            else if ["https", "http"].contains(url.scheme?.lowercased() ?? "") { NSWorkspace.shared.openInBackground(url) }
        }
    }
    private func updateQuestion(log: StudioLog) {
        guard let device, device.online, let thread = device.history.threads[id], thread.state == "waiting",
              let row = log.unanswered(turn:thread.turn), !row.id.isEmpty else {
            decision.isHidden = true
            resolution = ""
            needsLayout = true
            return
        }
        guard resolution != row.id else { return }
        // A single question replaces the previous question as a unit. Remove
        // old actions from the responder chain before exposing the next ID.
        let replacement = NSStackView()
        replacement.orientation = .horizontal
        replacement.spacing = 6
        replacement.distribution = .fillProportionally
        replaceSubview(decision, with: replacement)
        decision = replacement
        resolution = row.id
        answering = false
        if row.choices.isEmpty {
            let answer = NSTextField(string:"")
            answer.placeholderString = "Your reply"
            answer.target = self
            answer.action = #selector(answer(_:))
            decision.addArrangedSubview(answer)
        }
        for option in row.choices.isEmpty ? ["Reply"] : row.choices {
            let button = NSButton(title:option, target:self, action:#selector(answer(_:)))
            button.bezelStyle = .rounded
            decision.addArrangedSubview(button)
        }
        decision.isHidden = false
        needsLayout = true
    }

    @objc private func answer(_ sender: NSControl) {
        guard let device, device.online, !answering, !resolution.isEmpty else { return }
        let field = decision.arrangedSubviews.first as? NSTextField
        let value = field?.stringValue ?? (sender as? NSButton)?.title ?? ""
        let token = resolution
        guard !value.isEmpty else { return }
        answering = true
        for item in decision.arrangedSubviews { (item as? NSControl)?.isEnabled = false }
        device.request("answer", work:work, tab:id, fields:["id":token, "text":value]) { [weak self] reply in
            guard let self, self.resolution == token, reply["type"] as? String == "error" else { return }
            self.answering = false
            for item in self.decision.arrangedSubviews { (item as? NSControl)?.isEnabled = true }
            self.device?.problem(reply["text"] as? String ?? "Answer could not be delivered.", tab:self.id)
        }
    }

    // MARK: React Cloud Studio bridge

    private func reactSnapshot() -> JSONValue {
        guard let device, let tab = device.tab(id) else { return .object([:]) }
        let log = device.history.log(id)
        let thread = device.history.threads[id]
        let retry = device.history.retryable.contains(id)
        let running = thread?.busy == true || (tab.pending != nil && !retry)
        var rows = log.visibleRows().map { row in
            JSONValue.object([
                "kind": .string(row.kind), "text": .string(row.text), "label": .string(row.label),
                "id": .string(row.id), "choices": .array(row.choices.map(JSONValue.string))
            ])
        }
        if let pending = tab.pending {
            rows.append(.object(["kind": .string("user"), "text": .string(pending.text), "label": .string("You")]))
        }
        let question = log.unanswered(turn: thread?.turn ?? "").map { row in
            JSONValue.object(["id": .string(row.id), "text": .string(row.text), "choices": .array(row.choices.map(JSONValue.string))])
        }
        let status: String
        if !device.warning.isEmpty { status = device.warning }
        else if !device.online { status = device.detail.isEmpty ? "Draft on this Mac" : device.detail }
        else if let problem = device.history.problems[id], !problem.isEmpty { status = problem }
        else if !device.pressure.isEmpty { status = device.pressure }
        else if let thread, thread.state == "waiting" { status = "Waiting for your response" }
        else if let thread, thread.state == "stopping" { status = "Stopping…" }
        else if running { status = "Working…" }
        else { status = [tab.model, tab.effort.capitalized, "Return to send", "Shift-Return for a new line"].filter { !$0.isEmpty }.joined(separator: "  ·  ") }
        var value: [String: JSONValue] = [
            "workspace": .string(device.history.names[work] ?? device.layout.works.first { $0.id == work }?.caption ?? "Cloud workspace"),
            "agent": .string(tab.agent.title), "model": .string(tab.model), "effort": .string(tab.effort),
            "draft": .string(tab.draft), "rows": .array(rows), "pending": .bool(running),
            "online": .bool(device.online), "status": .string(status), "retryable": .bool(retry)
        ]
        if let question { value["question"] = question }
        return .object(value)
    }

    private func reactDraft(_ text: String) {
        guard let device else { return }
        device.update(id) { $0.draft = text }
        device.warm()
    }

    private func reactSubmit() {
        guard let device, let tab = device.tab(id), device.online, tab.pending == nil,
              device.history.threads[id]?.busy != true else { return }
        device.submit(id)
    }

    private func reactCancel() {
        guard let device, device.online else { return }
        device.cancel(id)
    }

    private func reactRetry() {
        guard let device, device.online, device.history.retryable.contains(id) else { return }
        device.deliver(id)
    }

    private func reactAnswer(id answerID: String, text: String) {
        guard let device, device.online, !answering, !answerID.isEmpty else { return }
        answering = true
        device.request("answer", work: work, tab: id, fields: ["id": answerID, "text": text]) { [weak self] reply in
            guard let self else { return }
            self.answering = false
            if reply["type"] as? String == "error" {
                self.device?.problem(reply["text"] as? String ?? "Answer could not be delivered.", tab: self.id)
            }
        }
    }

    private func reactAgent(_ title: String) {
        guard let agent = StudioAgent.allCases.first(where: { $0.title == title }) else { return }
        device?.update(id) { $0.agent = agent; $0.model = ""; $0.effort = ""; $0.mode = "" }
        device?.warm()
    }
}
