public import AppKit
import CmuxNextActions
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextHomeModel
import Foundation
import CmuxNextCompat
import UniformTypeIdentifiers

/// The Chief's settings: the V3 Minimal Control Card (`316px`) inside the Chief settings popover
/// (`HomeChiefProfileView`, ``showSection(_:)``):
///
/// - Header: centered compact avatar (click to change picture, drag-drop photo), always-highlighted
///   inline editable Chief name pill + trailing pencil cue, and quiet host subtitle (`Runs on this Mac`
///   / `Runs in the cloud` + optional host switch).
/// - Controls: borderless-at-rest picker rows for Harness, Model, Effort and (when supported) Speed;
///   hairline divider; Show Chief Pet toggle and (for Cloud Chiefs) Primary Chief, Connections, and Automations.
/// - Computer: hidden `computerRow` backing `attachedMachine` while `HomeChiefProfileView` renders the
///   Computer tab's live screen / gate card / control bar.
/// - Footer: left-aligned `More settings ↗` opening full Settings > Chief (`onAllSettings`).
///
/// The pickers read and write the engine of the brain that answers this
/// Chief (`HomeChiefEngineSource`): this Mac's `<mux home>/optchat/engine.json`,
/// or a paired server's brain through `chief.engine.get` / `chief.engine.set`
/// for a cloud Chief. optchat-chief reads it at each turn start (engine.rs),
/// so a change applies from the next turn.
@MainActor
public final class HomeChiefSettingsView: NSView {
    /// The V3 minimal control card's width; its height follows its content (`fittingSize`).
    public static let width: CGFloat = 316
    static let inset: CGFloat = 10
    /// The width of a grouped row's text (``HomeChiefFormGroup``): the card's column less the group's padding.
    static let groupWidth: CGFloat = width - 2 * inset - 2 * HomeChiefFormGroup.padding
    static let avatarSize: CGFloat = 40
    static let pickerWidth: CGFloat = 188
    /// The shown Chief's mux home (its avatar, traces, the brain line); `use` moves it.
    var muxHome: URL
    let avatarButton = HomeChiefAvatarButton(size: avatarSize)
    let nameField = ThemedTextField(string: "")
    let nameFieldDelegate = HomeChiefNameFieldDelegate()
    let nameControl: HomeChiefNameControl
    /// The Chief's newest name: the one the Home last gave (``setName(_:)``) or this card sent.
    var shownName = ""
    /// The text this card last put in the field. Only a text the person changed from it renames:
    /// the Home may move ``shownName`` on while the field is being edited, and leaving the
    /// untouched field then sent its old text back (2026-11-07: "Chief mom" saved, then "Chief").
    var fieldName = ""
    /// Where the brain runs, under the name: this Mac or the paired server.
    let place = ThemedLabel(labelWithString: "")
    let hostSeparator = ThemedLabel(labelWithString: "·")
    /// "Switch to …": the same Chief on its other host.
    let hostSwitch = HomeChiefLinkButton(title: "", action: #selector(switchHost))
    /// The centered V3 header (`avatarButton`, `nameControl`, quiet host line).
    let headerView = NSStackView()
    /// The place line the app set (``setHost(place:switchTo:)``); nil keeps the engine's own line.
    var hostPlace: String?
    let harness = HomeChiefQuietPopUpButton(frame: .zero, pullsDown: false)
    let model = HomeChiefQuietPopUpButton(frame: .zero, pullsDown: false)
    let effort = HomeChiefQuietPopUpButton(frame: .zero, pullsDown: false)
    /// Default or Fast; its row shows only where the turns' harness runs Fast (``HomeChiefEngineTitles/offersFast``).
    let speed = HomeChiefQuietPopUpButton(frame: .zero, pullsDown: false)
    /// The models picked per harness, the Model menu's Recent section; the app passes its defaults.
    public var recents = HomeChiefModelRecents()
    /// Kept for backward-compatible wiring by `CmuxNextApp`; Vault is cut from the V3 popover.
    public let vault = HomeChiefVaultSection()
    /// Gmail and Google Calendar (cmux issue 34263); the app sets ``HomeChiefConnectionsSection/source``.
    public let connections = HomeChiefConnectionsSection()
    /// UniiChat's one-line sign-in note under the Harness row (``ChiefBackend/hint``);
    /// hidden for every other harness.
    let harnessHint = ThemedLabel(wrappingLabelWithString: "")
    /// Why the engine could not be read or set, or a picture could not be used.
    let failure = ThemedLabel(wrappingLabelWithString: "")
    /// Kept unmounted (cut from the V3 popover; full Reactions / Classifier live in Settings > Chief).
    let reactionRows = HomeChiefReactionRows(width: HomeChiefSettingsView.groupWidth)
    /// The Chief's automations (issue 25573): hidden for a brain that keeps none (a hosted cloud Chief).
    let automationsHeader = HomeChiefMicroHeader(HomeEngineStrings.automationsSection)
    let automationRows = HomeChiefAutomationRows(width: HomeChiefSettingsView.width - 2 * HomeChiefSettingsView.inset)
    let appearanceHeader = ThemedLabel(labelWithString: HomeEngineStrings.appearanceSection)
    let appearanceRows = HomeChiefFormGroup()
    /// V3 quick controls below the hairline under Engine: `Show Chief Pet` and (Cloud) `Primary Chief`.
    let quickDivider = HomeChiefHairlineView()
    let quickRows = NSStackView()
    let connectionsDivider = HomeChiefHairlineView()
    let automationsDivider = HomeChiefHairlineView()
    let diagnosticsToggle = NSButton()
    let diagnostics = NSStackView()
    let stats = ThemedLabel(wrappingLabelWithString: "")
    let replies = ThemedLabel(wrappingLabelWithString: "")
    /// The full mux home path and the brain's tools (this Mac's brain only).
    let brain = ThemedLabel(wrappingLabelWithString: "")
    let links = NSStackView()
    /// This Mac's brain only: kept for `use(_:)` compatibility.
    var localViews: [NSView] = []
    let stack = NSStackView()
    var stackTopConstraint: NSLayoutConstraint?
    var stackBottomConstraint: NSLayoutConstraint?
    /// The profile's tabs' parts of the card (``showSection(_:)``); `addFullWidth` adds to ``filling``'s.
    let sections = HomeChiefSettingsSections()
    var filling: HomeChiefProfileTab?
    lazy var moreSettingsButton: HomeChiefFooterButton = {
        let button = HomeChiefFooterButton(title: HomeEngineStrings.moreSettings, target: self, action: #selector(openAllSettings))
        button.setAccessibilityIdentifier("cmux.home.chief.allSettings")
        return button
    }()
    lazy var footerBar: NSView = HomeChiefFooterButton.bar(moreSettingsButton)
    lazy var editChief: NSButton = moreSettingsButton
    var source: any HomeChiefEngineSource
    /// The engine the pickers last showed (the brain's answer), which a refused pick shows again.
    var shownEngine: HomeChiefSnapshot?
    /// The note says why the person's own change did not take (a pick, a picture): it stays
    /// through refreshes until their next change or another Chief.
    var changeFailed = false
    /// The harness whose backend check is running (`pickHarness`); nil when none is.
    var checkingHarness: String?
    /// Runs harness `id`'s backend check on this Mac's acpmux (`_acpmux/harness/doctor`, one real
    /// hello turn); true when it passed. The app sets it; unset, every harness passes.
    public var checkHarness: @MainActor (String) async -> Bool = { _ in true }
    /// The ids of this Mac's acpmux harnesses (`_acpmux/harnesses`), which the Harness picker
    /// offers after the official engines for a Chief whose brain runs on this Mac. The app sets
    /// it; unset, the picker offers only the official engines.
    public var listHarnesses: @MainActor () async -> [String] = { [] }
    /// What ``listHarnesses`` last returned.
    var listedHarnesses: [String] = []
    /// Renames the Chief: the daemon's set-title op for a Chief of this Mac, the account's
    /// `chief.update` for a cloud Chief. Nil when the name was saved, else why it was not.
    public var onRename: @MainActor (String) async -> HomeChiefRenameFailure? = { _ in nil }
    /// Makes this Chief the account's primary one (texts to the cmux line reach it); nil when it
    /// is primary now, else why not. The app sets it for a cloud Chief.
    public var onMakePrimary: @MainActor () async -> String? = { nil }
    /// The Primary Chief switch (what it means is its tooltip); hidden for a Chief with no account record (``setPrimary(_:)``).
    let primaryBox = NSSwitch()
    /// The Primary Chief row: its title at the leading edge, ``primaryBox`` at the trailing edge.
    lazy var primaryRowView: NSView = HomeChiefQuietRowView(title: HomeEngineStrings.primaryRow, control: primaryBox)
    /// Computer: where a Chief of this Mac does computer use, this Mac or a Cloud machine
    /// (``addComputerRow()``, cmux issue 36047); hidden for a Chief whose brain runs elsewhere.
    let computerRow = NSStackView()
    let computerPicker = ThemedPopUpButton(frame: .zero, pullsDown: false)
    let computerNote = HomeChiefSettingsView.footnote(HomeEngineStrings.computerMacNote)
    lazy var computerDesktop = HomeChiefLinkButton(title: HomeEngineStrings.computerShowDesktop, target: self,
                                                   action: #selector(showComputerDesktop))
    /// engine.json's `computer` the picker shows (`machine:<id>`); nil: this Mac.
    var shownComputer: String?
    /// The Computer Use pick on show changed (``attachedMachine``): the profile's Computer tab follows it.
    public var onComputerShown: () -> Void = {}
    /// The account's Cloud machines the Computer picker offers; the app sets it (unset: none).
    public var cloudComputers: @MainActor () -> [HomeChiefCloudComputer] = { [] }
    /// New Cloud Computer…: the app's own create flow (it asks before anything is made or paid).
    public var onNewCloudComputer: () -> Void = {}
    /// Show Desktop: the attached Cloud machine's (its id) screen in a cmux browser.
    public var onShowComputerDesktop: (String) -> Void = { _ in }
    /// Follows the shown Chief's default flag (``bindPrimary(directory:conversation:)``).
    var primaryWatch: Task<Void, Never>?
    /// Where Choose Picture… and Use Default Picture write, and for which Chief: the daemon's
    /// registry for a Chief of this Mac (set by the header view); nil writes this panel's
    /// mux home's files (a cloud Chief).
    public var pictureStore: (avatars: HomeChiefAvatars, chief: String)?
    /// The Chief's avatar changed on disk (its picture): read it again.
    public var onAvatar: () -> Void = {}
    /// Kept for backward-compatible wiring by `CmuxNextApp`; Memory is removed from the V3 popover.
    public var onShowMemory: () -> Void = {}
    /// More settings ↗: the app opens Settings > Chief (this popover is the minimal control card).
    public var onAllSettings: () -> Void = {}
    /// "Switch to …" under where the Chief runs: the app moves the Chief tab to the other host.
    public var onSwitchHost: () -> Void = {}
    /// The brain took a pick (harness, model or effort): the Home list reads the Chiefs' engines again.
    public var onEngineChanged: () -> Void = {}
    /// The content's height changed: the popover resizes to `fittingSize`.
    public var onResize: () -> Void = {}
    /// Choose Picture… runs its open panel over this window (the popover's
    /// parent), since the popover closes when the panel takes the keys.
    public var pictureWindow: () -> NSWindow? = { nil }
    /// Move and Scale for a chosen or dropped picture.
    let cropPanel = HomeChiefPictureCropPanel()
    /// The last picture write and whether it saved (Debug: `debug.home.api edit_picture`).
    private var pictureWrite: Task<Void, Never>?
    private var pictureSaved = false

    public init(muxHome: URL, source: any HomeChiefEngineSource) {
        self.muxHome = muxHome
        self.source = source
        nameControl = HomeChiefNameControl(field: nameField, action: #selector(editNameClicked))
        super.init(frame: NSRect(x: 0, y: 0, width: Self.width, height: 0))
        nameControl.displayButton.target = self
        hostSwitch.target = self
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityRole(.group)
        setAccessibilityLabel(HomeEngineStrings.title)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = Metrics.space1
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        let topConstraint = stack.topAnchor.constraint(equalTo: topAnchor)
        let bottomConstraint = stack.bottomAnchor.constraint(equalTo: bottomAnchor)
        stackTopConstraint = topConstraint
        stackBottomConstraint = bottomConstraint
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.width),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.inset),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.inset),
            topConstraint,
            bottomConstraint,
        ])
        buildHeader()
        addFullWidth(headerView)
        failure.font = Typography.caption
        failure.ink = .danger
        failure.preferredMaxLayoutWidth = Self.width - 2 * Self.inset - 16
        failure.isHidden = true
        let failureWrap = HomeChiefQuietRowView.inset(failure, horizontal: 8, top: 2, bottom: 4)
        failureContainer = failureWrap
        addFullWidth(failureWrap)
        for tab in HomeChiefProfileTab.allCases {
            let section = sections[tab]
            section.orientation = .vertical
            section.alignment = .leading
            section.spacing = 2
            section.setAccessibilityIdentifier("cmux.home.chief.section.\(tab.rawValue)")
            addFullWidth(section)
        }
        sections[.details].isHidden = true
        filling = .settings
        for (button, label) in [(harness, HomeEngineStrings.harness), (model, HomeEngineStrings.model), (effort, HomeEngineStrings.effort),
                                (speed, HomeEngineStrings.speed)] {
            button.target = self
            button.action = #selector(picked(_:))
            button.setAccessibilityLabel(label)
            addFullWidth(HomeChiefQuietRowView(title: label, control: button))
            if button === harness {
                harnessHint.font = Typography.caption
                harnessHint.ink = .secondary
                harnessHint.isHidden = true
                harnessHint.setAccessibilityIdentifier("cmux.home.chief.harnessHint")
                harnessHint.preferredMaxLayoutWidth = Self.width - 2 * Self.inset - 16
                let hintWrap = HomeChiefQuietRowView.inset(harnessHint, horizontal: 8, top: 0, bottom: 2)
                harnessHintContainer = hintWrap
                addFullWidth(hintWrap)
            }
        }
        speed.superview?.isHidden = true
        addFullWidth(quickDivider)
        quickRows.orientation = .vertical
        quickRows.alignment = .leading
        quickRows.spacing = 2
        addPrimaryRow(to: quickRows)
        addFullWidth(quickRows)
        addFullWidth(connectionsDivider)
        connections.onResize = { [weak self] in
            self?.syncDividers()
            self?.onResize()
        }
        addFullWidth(connections)
        addFullWidth(automationsDivider)
        addFullWidth(automationsHeader)
        automationRows.onAction = { [weak self] id, action in self?.changeAutomation(id, action) }
        addFullWidth(automationRows)
        showsAutomations = false
        filling = .computer
        addComputerRow()
        filling = nil
        addFullWidth(footerBar)
        syncDividers()
        showHarnessRow()
        refresh()
    }

    var failureContainer: NSView?
    var harnessHintContainer: NSView?

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    nonisolated public override var isFlipped: Bool { true }

    // MARK: Chief

    /// The brain this panel shows and sets: this Mac's (the default) or a
    /// paired server's (a cloud Chief), then a read of it.
    @discardableResult
    public func use(_ source: any HomeChiefEngineSource) -> Task<Void, Never> {
        self.source = source
        shownEngine = nil
        changeFailed = false
        checkingHarness = nil
        // A named Chief's panel keeps its own files (cx-327wl), never the default's.
        let files = (source as? HomeChiefLocalEngine)?.files ?? (source as? HomeChiefRemoteEngine)?.files ?? (source as? HomeChiefHostedEngine)?.files
        if let files, files.muxHome != muxHome {
            muxHome = files.muxHome
            brain.stringValue = String(format: HomeEngineStrings.brainFormat, muxHome.path)
        }
        for view in localViews { view.isHidden = !source.isLocal }
        showHarnessRow()
        let own = source is HomeChiefHostedEngine ? HomeEngineStrings.runsInCloud : HomeEngineStrings.runsHere
        place.stringValue = hostPlace ?? source.place.map { String(format: HomeEngineStrings.runsOnServerFormat, $0) } ?? own
        return refresh()
    }

    /// Where this Chief runs and the other host it can switch to.
    ///
    /// - Parameters:
    ///   - place: The line under the name ("Runs in the cloud"); nil keeps the engine's own line.
    ///   - switchTo: The other host's label ("cmux20", "Cloud"); nil hides the switch.
    public func setHost(place: String?, switchTo: String?) {
        hostPlace = place
        if let place { self.place.stringValue = place }
        hostSwitch.linkTitle = switchTo.map { String(format: HomeEngineStrings.switchHostFormat, $0) } ?? ""
        hostSwitch.setAccessibilityLabel(hostSwitch.linkTitle)
        let hidden = switchTo == nil
        hostSeparator.isHidden = hidden
        guard hostSwitch.isHidden != hidden else { return }
        hostSwitch.isHidden = hidden
        onResize()
    }

    /// The Harness row only for a brain whose harness the owner picks (not a hosted cloud Chief's).
    func showHarnessRow() {
        let hidden = !source.choosesHarness
        guard let row = harness.superview, row.isHidden != hidden else { return }
        row.isHidden = hidden
        if hidden {
            harnessHint.isHidden = true
            harnessHintContainer?.isHidden = true
        }
        onResize()
    }

    @objc func switchHost() {
        onSwitchHost()
    }

    @objc func editNameClicked() {
        _ = beginEditingName()
    }

    /// The conversation's title, shown in the name pill and edit field.
    public func setName(_ name: String) {
        shownName = name
        if nameField.currentEditor() == nil { show(name) }
    }

    /// Puts `name` in the field and display pill as the card's own text (``fieldName``).
    func show(_ name: String) {
        nameField.stringValue = name
        fieldName = name
        nameControl.setTitle(name)
    }

    /// The avatar the header shows: its picture, else its text (one or two characters).
    public func setAvatar(picture: NSImage?, text: String?) {
        avatarButton.show(picture: picture, text: text)
    }

    /// Puts the keyboard in the name field, as a click on the name pill does; false when the card is
    /// not on screen. `debug.home.drive {action: "chief_name"}` uses it, so a capture can edit the name.
    @discardableResult
    public func beginEditingName() -> Bool {
        nameControl.setEditing(true)
        let became = window?.makeFirstResponder(nameField) ?? false
        if !became { nameControl.setEditing(false) }
        return became
    }

    /// Ends an edit in progress (the name), so a close keeps it and returns to the pill state.
    public func commitEditing() {
        if nameField.currentEditor() != nil {
            window?.makeFirstResponder(nil)
        }
        nameControl.setEditing(false)
    }

    /// Return, or the end of an edit: a new, non-empty name renames the Chief.
    @objc func renamed() {
        commitName()
        nameControl.setEditing(false)
    }

    /// Renames the Chief to the field's new, non-empty name; nil when the name is no change. A
    /// rename the daemon refuses (or with no daemon to send it to) shows the kept name again and
    /// says so, unless a newer name came since. The Home reads the title again on every
    /// transcript or typing change (`setName`), so the kept name arriving meanwhile is no newer name.
    @discardableResult
    func commitName() -> Task<Void, Never>? {
        // A blank name, or a text the person never changed, renames nothing: the field shows the
        // name the Chief keeps now. A new name shows as it is saved, without the spaces around it
        // (Rust's `chief_settings.nameCommit`).
        let commit = HomeChiefCardRules.nameCommit(nameField.stringValue, fieldName: fieldName, shownName: shownName)
        show(commit.show)
        guard let name = commit.rename else { return nil }
        let kept = shownName
        shownName = name
        // task-owner: one rename; ends with the owner's answer
        return Task { [weak self] in
            guard let self else { return }
            let failure = await onRename(name)
            guard shownName == name || shownName == kept else { return }
            guard let failure else {
                // A saved name: an earlier rename's note no longer applies.
                if changeFailed, !self.failure.isHidden { hideNote() }
                return
            }
            shownName = kept
            // Still in the field after Return: it shows the kept name too, unless the person typed on.
            if nameField.currentEditor() == nil || nameField.stringValue == name { show(kept) }
            note(HomeEngineStrings.renameFailed(failure), kept: true)
        }
    }

    // MARK: Picture

    /// The avatar's menu: a picture of your own, or the bundled one again (backgrounds plan phase 4).
    @objc func showPictureMenu() {
        let menu = NSMenu()
        let choose = NSMenuItem(title: HomeEngineStrings.choosePicture, action: #selector(choosePicture), keyEquivalent: "")
        let reset = NSMenuItem(title: HomeEngineStrings.useDefaultPicture, action: #selector(useDefaultPicture), keyEquivalent: "")
        for item in [choose, reset] {
            item.target = self
            menu.addItem(item)
        }
        GlassMenu.popUpOrFallback(menu, from: avatarButton, preferred: .below) { menu.popUp(positioning: nil, at: CmuxPopoverAnchor.menuPoint(in: avatarButton), in: avatarButton) }
    }

    @objc func choosePicture() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = HomeChiefFiles.pictureTypes
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        let use = { [weak self] (response: NSApplication.ModalResponse) in
            guard response == .OK, let url = panel.url else { return }
            self?.editPicture(url)
        }
        if let window = pictureWindow() ?? window { panel.beginSheetModal(for: window, completionHandler: use) } else { use(panel.runModal()) }
    }

    @objc func useDefaultPicture() {
        usePicture(nil)
    }

    /// A chosen or dropped picture opens in Move and Scale (``HomeChiefPictureCropPanel``), as
    /// Messages edits a contact photo; Save makes the circle's square the Chief's picture. A GIF
    /// is kept whole (its frames move); a file that is no picture says so.
    @discardableResult
    func editPicture(_ source: URL) -> Task<Void, Never> {
        changeFailed = false
        // task-owner: one picture read for the editor (off the main actor); ends when the editor shows
        return Task { [weak self] in
            // The person waits for the editor: the read runs at their priority, off the main actor.
            // nil: a GIF, kept whole; .some(nil): no picture ImageIO reads.
            let image = await Task.detached(priority: .high) { () -> CGImage?? in
                HomeChiefPictureCrop.isAnimated(source) ? nil : .some(HomeChiefPictureCrop.editorImage(at: source))
            }.value
            guard let image else {
                self?.usePicture(source)  // a GIF: kept whole
                return
            }
            guard let self else { return }
            guard let image else {
                NSSound.beep()
                note(HomeEngineStrings.pictureUnreadable, kept: true)
                return
            }
            cropPanel.show(image, over: pictureWindow() ?? window) { [weak self] picture in
                self?.usePicture(picture)
            }
        }
    }

    /// Makes `picture` (a crop saved in Move and Scale) the shown Chief's picture.
    @discardableResult
    func usePicture(_ picture: ChiefAvatarPicture) -> Task<Void, Never> {
        writePicture { try await $0.avatars.setPicture(picture, chief: $0.chief) }
    }

    /// Says `text` on the card's note line (another part's refused change, such as an upload),
    /// kept until the person's next change, as a refused picture's note is.
    public func showNote(_ text: String) {
        note(text, kept: true)
    }

    /// Makes `source` the shown Chief's picture (nil: the default again) through
    /// ``pictureStore`` (the daemon's registry for a Chief of this Mac, else its files),
    /// then has the header (and this panel's avatar) read it; a picture that could not be
    /// used says so, with a beep, since the open panel closed the card (the note waits for its
    /// next open).
    @discardableResult
    func usePicture(_ source: URL?) -> Task<Void, Never> {
        writePicture { store in
            if let source { try await store.avatars.setPicture(from: source, chief: store.chief) } else {
                try await store.avatars.clearPicture(chief: store.chief)
            }
        }
    }

    private func writePicture(_ write: @escaping @MainActor ((avatars: HomeChiefAvatars, chief: String)) async throws -> Void) -> Task<Void, Never> {
        let store = pictureStore ?? (avatars: HomeChiefAvatars(muxHome: muxHome), chief: HomeChiefAvatars.defaultChief)
        changeFailed = false
        // task-owner: one picture write (registry or files), then the header reads it
        let task = Task { [weak self] in
            let written: Bool
            do {
                try await write(store)
                written = true
            } catch {
                written = false
            }
            guard let self else { return }
            pictureSaved = written
            if written {
                hideNote()
                onAvatar()
            } else {
                NSSound.beep()
                note(HomeEngineStrings.pictureUnreadable, kept: true)
            }
        }
        pictureWrite = task
        return task
    }

    #if DEBUG || CMUX_BENCH_HOOKS
    /// Opens `source` in Move and Scale as a pick or a drop does, at `zoom`, and with `save`
    /// presses Save and waits for the write. Nil when the editor did not open, else whether the
    /// picture was saved (false when not asked to save).
    public func debugEditPicture(_ source: URL, zoom: CGFloat?, save: Bool) async -> Bool? {
        await editPicture(source).value
        guard let editor = cropPanel.view else { return nil }
        if let zoom { editor.canvas.setZoom(zoom) }
        guard save else { return false }
        pictureSaved = false
        editor.saved()
        await pictureWrite?.value
        return pictureSaved
    }
    #endif
}
