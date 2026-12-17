import AppKit
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextHomeModel
import CmuxNextSettings
import Foundation

/// The card's engine rows (`HomeChiefSettingsView`): reading the brain's engine, writing a pick,
/// and saying why one did not take.
extension HomeChiefSettingsView {
    // MARK: Engine

    /// The brain this panel shows and sets: this Mac's (the default) or a
    /// paired server's (a cloud Chief), then a read of it.
    @discardableResult
    public func use(_ source: any HomeChiefEngineSource) -> Task<Void, Never> {
        self.source = source
        engineSourceID = UUID()
        engineWrite = nil
        shownEngine = nil
        changeFailed = false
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

    /// Re-reads the engine and the last turns (a new message or a turn's
    /// end) off the main actor, then shows them, or why it could not.
    @discardableResult
    public func refresh() -> Task<Void, Never> {
        let source = source
        let home = muxHome
        let readID = UUID()
        engineReadID = readID
        // task-owner: one read off the main actor; ends when it is shown
        return Task { [weak self] in
            // The automations come in their own read, so a slow engine read never holds them.
            self?.refreshAutomations()
            // This Mac's acpmux harnesses, for a brain that runs here (a paired server's are its own).
            if let self, source.isLocal {
                let harnesses = await listHarnesses()
                let models = await listModels()
                guard engineReadID == readID else { return }
                listedAnswer = harnesses
                catalog = models.map(Self.daemonJSON) ?? catalog
            }
            let result = await Task.detached { () async -> Result<HomeChiefSnapshot, HomeChiefEngineError> in
                do { return .success(try await source.read()) } catch let error as HomeChiefEngineError { return .failure(error) } catch { return .failure(.other(String(describing: error))) }
            }.value
            // A read of the Chief shown before (another conversation) is not shown.
            guard let self, engineReadID == readID, engineWrite == nil, self.source.isLocal == source.isLocal, self.source.place == source.place, muxHome == home else { return }
            switch result {
            case .success(let snapshot): show(snapshot)
            case .failure(let error): say(error, readable: false)
            }
        }
    }

    /// Sets (nil: clears) one engine field on the brain, then shows the result.
    @discardableResult
    public func pick(_ key: String, _ value: String?) -> Task<Void, Never> {
        pick([key: value])
    }

    /// Sets (nil: clears) engine fields on the brain in one write, then shows
    /// the result. A write the brain refuses shows what it still runs again,
    /// so a popup never keeps a value the brain did not take.
    @discardableResult
    func pick(_ fields: [String: String?]) -> Task<Void, Never> {
        let source = source
        let home = muxHome
        changeFailed = false
        engineReadID = UUID()
        let sourceID = engineSourceID
        let previous = engineWrite
        let writeID = UUID()
        engineWriteID = writeID
        // task-owner: the pick follows the previous write and releases its handle on completion
        let write = Task { [weak self] in
            await previous?.value
            let result = await Task.detached { () async -> Result<HomeChiefSnapshot, HomeChiefEngineError> in
                do { return .success(try await source.set(fields)) } catch let error as HomeChiefEngineError { return .failure(error) } catch { return .failure(.other(String(describing: error))) }
            }.value
            // A pick for the Chief shown before (another conversation, or its other host) is not shown.
            guard let self, engineSourceID == sourceID, muxHome == home, self.source.isLocal == source.isLocal,
                  self.source.place == source.place else { return }
            let latest = engineWriteID == writeID
            if latest { engineWrite = nil }
            engineReadID = UUID()
            switch result {
            case .success(let snapshot):
                // Keep the last accepted pick for rollback without moving the controls mid-write.
                if latest { show(snapshot) } else { shownEngine = snapshot }
                onEngineChanged()
            case .failure(let error):
                guard latest else { return }
                if let shownEngine { show(shownEngine) }
                say(error, readable: true)
            }
        }
        engineWrite = write
        return write
    }

    /// Says `error`; the pickers stay usable only when the brain answered before. A pick's error
    /// (`readable`: the brain answered, then refused) stays until the next change.
    func say(_ error: HomeChiefEngineError, readable: Bool) {
        if !readable { for button in pickers { button.isEnabled = false } }
        note(error.text, kept: readable)
    }

    /// Shows `text` in the note and has VoiceOver say it once (a refresh that says the same again,
    /// such as a brain that still does not answer, is not announced again); `kept` keeps it through
    /// refreshes. The card may be closed (a picture's open panel closed it): the announcement then
    /// comes from the main window.
    func note(_ text: String, kept: Bool) {
        let changed = failure.isHidden || failure.stringValue != text
        failure.stringValue = text
        failure.isHidden = false
        failureContainer?.isHidden = false
        // The avatar's tooltip opens below it, over this note: it steps aside while the note shows.
        avatarButton.themedToolTip = nil
        changeFailed = kept
        if changed {
            var element: Any = NSApp as Any
            if failure.window?.isVisible == true { element = failure } else if let main = NSApp.mainWindow { element = main }
            NSAccessibility.post(element: element, notification: .announcementRequested,
                                 userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
        }
        onResize()
    }

    /// The card closed: a note about a change is said and seen, so the next open starts clear. A
    /// picture's note, set after its open panel closed the card, waits for the next open.
    func cardClosed() {
        vault.close()
        connections.close()
        guard changeFailed else { return }
        hideNote(resize: false)
    }

    /// Hides the note; the avatar's tooltip comes back.
    func hideNote(resize: Bool = true) {
        changeFailed = false
        failure.isHidden = true
        failureContainer?.isHidden = true
        avatarButton.themedToolTip = HomeEngineStrings.changePicture
        if resize { onResize() }
    }

    func show(_ snapshot: HomeChiefSnapshot) {
        shownEngine = snapshot
        if !changeFailed, !failure.isHidden { hideNote(resize: false) }
        for button in pickers { button.isEnabled = true }
        let shown = titles(snapshot)
        fillHarness(snapshot, shown)
        showHarnessHint()
        // One flat list, as Meet Chief's: no family headers, no Recent section (Lucas 2026-12-08).
        // Without a resolved model, selecting index zero would claim the first family runs.
        let automatic = snapshot.model == nil && shown.standingModel == nil
        fill(model, shown.models, current: snapshot.model, standing: shown.standingModel,
             head: automatic ? HomeEngineStrings.automaticModel : shown.defaultModel, headed: automatic)
        // Each model's catalog description and the id a pick writes, as its tooltip.
        let details = Dictionary(shown.menu.items.map { ($0.value, $0.detail) }, uniquingKeysWith: { first, _ in first })
        for item in model.itemArray {
            if let value = item.representedObject as? String, case let detail?? = details[value] { item.toolTip = detail }
        }
        fill(effort, shown.namedEfforts, current: snapshot.effort, standing: shown.standingEffort, head: shown.defaultEffort)
        // Standard is the brain's "default" speed: it clears the field, as Default did.
        fill(speed, [("fast", HomeEngineStrings.speedFast)], current: snapshot.speed == "default" ? nil : snapshot.speed, standing: nil,
             head: HomeEngineStrings.speedStandard, headed: true)
        if let row = speed.superview, row.isHidden == shown.offersFast { row.isHidden = !shown.offersFast }
        reactionRows.show(snapshot)
        showComputer(snapshot.computer)
        stats.stringValue = snapshot.turns.first.map(HomeEngineStrings.lastTurn) ?? HomeEngineStrings.noTurn
        // Which engine answered each recent reply (the trace's turn.end).
        replies.stringValue = snapshot.turns.isEmpty ? ""
            : HomeEngineStrings.answeredBy + "\n" + snapshot.turns.map(HomeEngineStrings.reply).joined(separator: "\n")
        replies.isHidden = snapshot.turns.isEmpty
        // A hosted cloud Chief whose brain is off answers no message: say so, never a silent Chief.
        if snapshot.brainOff, !changeFailed {
            note(HomeEngineStrings.hostedBrainOff, kept: false)
        } else {
            onResize()
        }
    }

    /// `values` (value, title), and the current value kept even when it is not one of them (titled by
    /// `title`). While nothing is chosen the `standing` row is selected: the picker says what runs
    /// ("Opus 5.5", "Medium"), with no "Default" item (Lucas 2026-12-08: "don't show default anywhere").
    /// A `head` item (value nil: clears the field) comes first when `headed` (Speed's Standard), when
    /// there is no row at all, or on a pinned FFI older than the standing rows (its "Default (…)").
    /// Rust's `chief_settings.popupItems`.
    func fill(_ button: NSPopUpButton, _ values: [(value: String, title: String)], current: String?, standing: String?,
              head: String, headed: Bool = false, title: (String) -> String = { $0 }) {
        button.removeAllItems()
        let popup = HomeChiefCardRules.popupItems(values, current: current, currentTitle: current.map(title), standing: standing)
        let headed = headed || popup.selectedItem == nil || popup.items.isEmpty
        if headed {
            button.addItem(withTitle: head)
            button.lastItem?.representedObject = nil
        }
        for item in popup.items {
            // Added as items, not by title: two ids can read as one name, and addItem(withTitle:) keeps only one.
            let entry = NSMenuItem(title: item.title, action: nil, keyEquivalent: "")
            entry.representedObject = item.value
            // A value shown by a name keeps its id where a person can still find it.
            entry.toolTip = item.toolTip
            button.menu?.addItem(entry)
        }
        button.selectItem(at: headed ? popup.selected : popup.selectedItem ?? 0)
    }

    /// The Harness picker's Connect other models… item, which opens Settings > Models.
    static let connectModels = "__connect-models__"

    /// The Harness picker as Settings > Chief's Backend menu (``HomeChiefBackendList``): this Mac's
    /// backends (every one the model picker lists that a Chief can run on), Claude Code selected
    /// while none is chosen, and Connect other models… last. A brain on another host lists the brain's own harnesses.
    func fillHarness(_ snapshot: HomeChiefSnapshot, _ shown: HomeChiefEngineTitles) {
        let titles = Dictionary(shown.harnesses.map { ($0.value, $0.title) }, uniquingKeysWith: { first, _ in first })
        let list: [HomeChiefBackendList.Backend] = if source.isLocal, let listedAnswer {
            HomeChiefBackendList.parse(listedAnswer, particleOpen: DesignSettings.shared.releaseGate("particleInferenceRelease")) { id in
                HomeChiefBackendList.displayName(id, given: titles[id], fallback: { _ in id.chiefHarnessName })
            }
        } else {
            shown.harnesses.map { pick in
                HomeChiefBackendList.Backend(
                    id: pick.value,
                    name: HomeChiefBackendList.displayName(pick.value, given: pick.title, fallback: { _ in pick.value.chiefHarnessName })
                )
            }
        }
        let menu = HomeChiefBackendList.options(list, harness: snapshot.harness)
        harness.removeAllItems()
        for row in menu.rows {
            // Added as items, not by title: two ids can read as one name, and addItem(withTitle:) keeps only one.
            let item = NSMenuItem(title: row.unavailable == nil ? row.name : HomeEngineStrings.backendUnavailable(row.name),
                                  action: nil, keyEquivalent: "")
            item.representedObject = row.id
            item.toolTip = row.unavailable ?? (row.name == row.id ? nil : row.id)
            harness.menu?.addItem(item)
        }
        harness.menu?.addItem(.separator())
        let connect = NSMenuItem(title: HomeEngineStrings.connectOtherModels, action: nil, keyEquivalent: "")
        connect.representedObject = Self.connectModels
        harness.menu?.addItem(connect)
        harness.selectItem(at: max(0, menu.rows.firstIndex { $0.id == menu.selected } ?? 0))
    }

    /// The pickers, in the card's order.
    var pickers: [NSPopUpButton] { [harness, model, effort, speed, computerPicker] }

    /// The rows' items for `snapshot`. A brain that has not listed its models yet (it is starting) shows
    /// this Mac's catalog for its harness, so the rows name a model, not "Default".
    func titles(_ snapshot: HomeChiefSnapshot) -> HomeChiefEngineTitles {
        HomeChiefEngineTitles(Self.listing(snapshot, catalog: source.isLocal ? catalog : nil), listed: listedHarnesses)
    }

    /// `snapshot`, with this Mac's catalog models and efforts for its harness while the brain lists none.
    static func listing(_ snapshot: HomeChiefSnapshot, catalog: CmuxNextDaemon.JSONValue?) -> HomeChiefSnapshot {
        guard snapshot.models.isEmpty, let catalog else { return snapshot }
        let harness = snapshot.harness ?? snapshot.effective?.harness ?? ChiefBackend.claude.id
        let models = HomeChiefOnboardingChief.catalogModels(harness, catalog: catalog, keepDefault: true)
        guard !models.isEmpty else { return snapshot }
        var listed = snapshot
        listed.models = models
        if listed.efforts.isEmpty {
            listed.efforts = models.first(where: { $0.id != "default" && $0.efforts?.isEmpty == false })?.efforts ?? []
        }
        return listed
    }

    /// `value` as the daemon's JSON type: the same cases, so no encode and decode.
    nonisolated static func daemonJSON(_ value: CmuxNextSettings.JSONValue) -> CmuxNextDaemon.JSONValue {
        switch value {
        case .null: .null
        case .bool(let bool): .bool(bool)
        case .number(let number): .number(number)
        case .string(let string): .string(string)
        case .array(let array): .array(array.map(daemonJSON))
        case .object(let object): .object(object.mapValues(daemonJSON))
        }
    }

    @objc func picked(_ sender: NSPopUpButton) {
        let value = sender.selectedItem?.representedObject as? String
        if sender == harness, value == Self.connectModels {
            // Connect other models… picks nothing: the harness shown stays selected.
            if let shownEngine { fillHarness(shownEngine, titles(shownEngine)) }
            onConnectModels()
            return
        }
        // The row that stands for what runs, picked while nothing is chosen, writes nothing: the
        // field keeps following the harness's default when that default changes.
        if engineWrite == nil, let shownEngine, Self.isStanding(value, of: sender == model ? "model" : sender == effort ? "effort" : nil,
                                            shown: shownEngine, titles: titles(shownEngine)) { return }
        switch sender {
        case harness: pickHarness(value)
        case model: pickModel(value)
        case speed: pick("speed", value)
        default: pick("effort", value)
        }
    }

    /// Whether `value` is the standing row of `field` ("model", "effort") while `shown` has none chosen.
    nonisolated static func isStanding(_ value: String?, of field: String?, shown: HomeChiefSnapshot,
                                       titles: HomeChiefEngineTitles) -> Bool {
        guard let value else { return field == "model" && shown.model == nil && titles.standingModel == nil }
        switch field {
        case "model": return shown.model == nil && value == titles.standingModel
        case "effort": return shown.effort == nil && value == titles.standingEffort
        default: return false
        }
    }

    /// Sets the model `value` (nil: the harness's default). A chosen effort the new model does not take, or
    /// Fast on a model that has none, is cleared in the same write, so the next turn never
    /// starts on a level the model refuses. Rust's `chief_settings.modelPick`.
    @discardableResult
    func pickModel(_ value: String?) -> Task<Void, Never> {
        pick(HomeChiefCardRules.modelPick(value, shown: shownEngine))
    }

    /// Sets the harness `value` (nil: the brain's default). A new harness starts on its own default model and
    /// effort, as Meet Chief's harness step does: the brain keeps a field it is not sent, and another
    /// harness's model would not run on this one. The pick is written at once, with no backend check
    /// first (Lucas 2026-12-08: "just optimistically let the user choose"); a harness the brain refuses
    /// shows what it still runs, and the note says why. Rust's `chief_settings.harnessPick`.
    @discardableResult
    func pickHarness(_ value: String?) -> Task<Void, Never> {
        showHarnessHint()
        return pick(HomeChiefCardRules.harnessPick(value, shown: shownEngine, local: source.isLocal).fields)
    }

    /// Whether a harness pick keeps the harness the turns run on: the chosen one again, or, while
    /// none is chosen, the harness Default runs picked by name. Default picked while a harness is
    /// chosen counts as a change, since what Default would run is not known then.
    /// Rust's `chief_settings.keepsHarness`.
    nonisolated static func keepsHarness(_ value: String?, shown: HomeChiefSnapshot?) -> Bool {
        HomeChiefCardRules.keepsHarness(value, shown: shown)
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

    /// This Mac's harnesses: the Harness list (Settings > Chief's Backend menu) and the model catalog the
    /// Model and Effort rows read while the brain starts.
    package func useHarnesses(_ harnesses: any ChiefBackendHarnesses) {
        listHarnesses = { [weak harnesses] in try? await harnesses?.harnessList() }
        listModels = { [weak harnesses] in try? await harnesses?.models() }
    }

    /// The hint under the Harness row: only UniiChat's (sign in with `cmux harness login unii` first), since
    /// the other engines' sign-in is the brain host's own (a cloud Chief's runs on its server).
    func showHarnessHint() {
        guard source.choosesHarness else { return }
        let unii = harness.selectedItem?.representedObject as? String == ChiefBackend.unii.id
        let hint = unii ? ChiefBackend.unii.hint : nil
        harnessHint.stringValue = hint ?? ""
        let hidden = hint == nil
        let changed = harnessHint.isHidden != hidden
        harnessHint.isHidden = hidden
        harnessHintContainer?.isHidden = hidden
        if changed { onResize() }
    }
}
