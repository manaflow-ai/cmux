import AppKit
import CmuxNextDesign

/// Layout 4, the quiet progressive lens. It opens small: four levers (Harness, Model, Effort, Permissions), each a
/// name with its value, and one line for the account and endpoint. Effort and Permissions step to their next value
/// in place. Model, Harness, or any letter typed, opens the searchable browser inside the same panel, which grows
/// to hold it and comes back when a model is picked or Esc is pressed. Nothing else opens: one surface from start
/// to end.
///
/// Keys while it is small: Up and Down, or Tab and Shift-Tab, move between the levers, and past the last one to
/// "More Settings…" at the base; Return, Space or Right acts on one (Left steps a value back); a letter opens the
/// browser on a search; Esc closes. With the browser open the
/// keys are the search field's and the list's (Up, Down and Tab move, Return picks, Esc folds it).
final class HomeChiefPickerLens: HomeChiefPickerContentView {
    private enum Lever: String, CaseIterable {
        case harness, model, effort, mode

        var id: String { "lever:\(rawValue)" }
    }

    /// What the browser lists: the running harness's models, or every harness with its models.
    private enum Browser { case models, harnesses }

    private let levers = HomeChiefPickerRows()
    private let search = HomeChiefPickerSearchField()
    private let list = HomeChiefPickerList()
    private let receipt = HomeChiefPickerContentView.makeReceipt()
    private let browserLine = HomeChiefPickerContentView.makeHairline()
    private let receiptLine = HomeChiefPickerContentView.makeHairline()
    private var browser: Browser?
    private var query = ""
    /// The keyboard is on "More Settings…" (past the last lever).
    private var moreFocused = false { didSet { more.showsFocus = moreFocused } }

    private static let width: CGFloat = 332
    private static let radius: CGFloat = 18
    /// The levers' inset from the surface; the surface's radius less it is theirs (12).
    private static let inset: CGFloat = 6
    private static let lever: CGFloat = 36
    private static let field: CGFloat = 30
    private static let listHeight: CGFloat = 212
    private static let base: CGFloat = 30

    override init(context: HomeChiefPickerContext, ink: HomeChiefOnboardingInk) {
        super.init(context: context, ink: ink)
        levers.metrics = HomeChiefPickerRowMetrics(rowHeight: Self.lever, inset: Self.inset, pad: 10, radius: Self.radius - Self.inset, reservesCheck: false)
        addSubview(levers)
        search.cornerRadius = Self.radius - Self.inset
        for view in [search, list] as [NSView] {
            view.wantsLayer = true
            view.isHidden = true
            addSubview(view)
        }
        adopt(hairlines: [browserLine, receiptLine], captions: [receipt])
        addSubview(more)
        levers.onPointer = { [weak self] in self?.moreFocused = false }
        browserLine.isHidden = true
        levers.onPick = { [weak self] row in
            guard let self, let lever = Lever.allCases.first(where: { $0.id == row.id }) else { return }
            act(on: lever, step: 1)
        }
        list.rows.onPick = { [weak self] row in
            guard let self else { return }
            pick(row)
            // A pick is the browser's whole purpose: it folds back to the levers, which now show the pick.
            if row.isEnabled { fold() }
        }
        search.onChange = { [weak self] text in
            guard let self else { return }
            query = text.trimmingCharacters(in: .whitespaces)
            refresh()
            list.rows.highlightDefault()
            list.reveal()
        }
        search.onCommand = { [weak self] command in
            guard let self else { return false }
            switch command {
            case .up, .backtab: list.move(-1)
            case .down, .tab: list.move(1)
            case .enter: list.rows.activate()
            case .escape: fold()
            case .left, .right: return false
            }
            return true
        }
    }

    required init?(coder: NSCoder) { nil }

    override var cornerRadius: CGFloat { Self.radius }

    override var preferredSize: NSSize {
        let small = 2 * Self.inset + CGFloat(Lever.allCases.count) * Self.lever + 1 + Self.base
        return NSSize(width: Self.width, height: browser == nil ? small : small + 1 + Self.inset + Self.field + 2 + Self.listHeight)
    }

    override var initialResponder: NSView? { self }
    override var acceptsFirstResponder: Bool { true }
    override var focusRingType: NSFocusRingType {
        get { .none }
        set {}
    }

    // MARK: Levers

    private func leverRows() -> [HomeChiefPickerRow] {
        let efforts = context.effortRows
        let open = "chevron.down", shut = "chevron.right", steps = "chevron.up.chevron.down"
        return [
            HomeChiefPickerRow(id: Lever.harness.id, title: HomeChiefOnboardingStrings.harness,
                               detail: context.harness.map(HomeChiefOnboardingStrings.harnessName) ?? HomeChiefOnboardingStrings.defaultModel,
                               glyph: browser == .harnesses ? open : shut, valueLeads: true),
            HomeChiefPickerRow(id: Lever.model.id, title: HomeChiefOnboardingStrings.model, detail: context.modelName,
                               glyph: browser == .models ? open : shut, valueLeads: true),
            HomeChiefPickerRow(id: Lever.effort.id, title: HomeChiefOnboardingStrings.effort,
                               detail: context.engine?.effortTitle ?? HomeChiefOnboardingStrings.noEffort, glyph: efforts.isEmpty ? nil : steps,
                               isEnabled: efforts.contains { $0.isEnabled }, valueLeads: true),
            HomeChiefPickerRow(id: Lever.mode.id, title: HomeChiefOnboardingStrings.permissions,
                               detail: HomeChiefOnboardingStrings.modeName(context.mode), glyph: steps, isEnabled: context.canChooseMode,
                               valueLeads: true),
        ]
    }

    /// Harness and Model open their browser (or fold it when it is theirs); Effort and Permissions take the value
    /// `step` places on from the picked one, around the end.
    private func act(on lever: Lever, step: Int) {
        switch lever {
        case .harness: browser == .harnesses ? fold() : unfold(.harnesses)
        case .model: browser == .models ? fold() : unfold(.models)
        case .effort: cycle(context.effortRows, by: step)
        case .mode: cycle(context.modeRows, by: step)
        }
    }

    private func cycle(_ rows: [HomeChiefPickerRow], by step: Int) {
        let choices = rows.filter(\.isEnabled)
        guard choices.count > 1 else { return }
        let at = choices.firstIndex { $0.isOn } ?? (step > 0 ? -1 : 0)
        let next = ((at + step) % choices.count + choices.count) % choices.count
        pick(choices[next])
    }

    // MARK: The browser

    /// Opens the browser in place: the panel grows to hold it, the field takes the keyboard, and `seed` (a letter
    /// typed on the levers) is its first text.
    private func unfold(_ kind: Browser, seed: String = "") {
        let opening = browser == nil
        browser = kind
        query = seed
        for view in [search, list] as [NSView] { view.isHidden = false }
        browserLine.isHidden = false
        _ = FocusRoute(.person, "Meet Chief: the lens opened its browser").moveKeyboard(in: window, to: search.field)
        search.stringValue = seed
        refresh()
        list.rows.highlightDefault()
        list.reveal()
        guard opening else { return }
        onResize(true)
        // The browser fades in as the panel makes room; the levers above it do not move.
        for view in [search, list] as [NSView] {
            guard let layer = view.layer else { continue }
            Motion.overlays.set(layer, "opacity", to: Float(1), fade: .fadeIn, from: Float(0))
        }
    }

    /// Closes the browser: the panel comes back to the levers, which keep the keyboard.
    private func fold() {
        guard browser != nil else { return }
        browser = nil
        query = ""
        search.stringValue = ""
        for view in [search, list] as [NSView] { view.isHidden = true }
        browserLine.isHidden = true
        _ = FocusRoute(.person, "Meet Chief: the lens closed its browser").moveKeyboard(in: window, to: self)
        refresh()
        onResize(true)
    }

    override func refresh() {
        super.refresh()
        levers.setRows(leverRows())
        levers.applyInk(ink)
        if levers.highlighted == nil, browser == nil, !moreFocused { levers.highlight(Lever.model.id) }
        receipt.stringValue = context.receipt(context.harness)
        search.applyInk(ink)
        list.applyInk(ink)
        guard let browser else { return }
        let rows: [HomeChiefPickerRow]
        if !query.isEmpty || browser == .harnesses {
            rows = context.groupedRows(query: query)
        } else {
            rows = context.harness.map { context.modelRows(harness: $0) } ?? context.groupedRows()
        }
        list.setRows(rows, emptyText: query.isEmpty ? nil : HomeChiefOnboardingStrings.noMatch(query))
        if list.rows.highlighted == nil { list.rows.highlightDefault() }
    }

    override func layout() {
        super.layout()
        let width = bounds.width, line = hairline
        levers.frame = CGRect(x: 0, y: 0, width: width, height: levers.fittingHeight)
        // The browser hangs from the levers, so it holds still while the panel's base moves.
        let top = levers.frame.maxY
        browserLine.frame = CGRect(x: 0, y: top, width: width, height: line)
        search.frame = CGRect(x: Self.inset, y: top + 1 + Self.inset, width: width - 2 * Self.inset, height: Self.field)
        list.frame = CGRect(x: 0, y: search.frame.maxY + 2, width: width, height: Self.listHeight)
        let base = bounds.height - Self.base
        receiptLine.frame = CGRect(x: 0, y: base - line, width: width, height: line)
        let height = ceil(receipt.naturalSize.height)
        let moreX = placeMore(trailing: width - 10, midY: base + Self.base / 2)
        receipt.frame = CGRect(x: 16, y: (base + (Self.base - height) / 2).rounded(), width: max(0, moreX - 16 - 8), height: height)
    }

    /// Moves between the levers; past the last one the keyboard goes to "More Settings…".
    private func stepLever(_ delta: Int) {
        let before = levers.highlighted
        levers.move(delta)
        guard delta > 0, levers.highlighted == before else { return }
        levers.highlight(nil)
        moreFocused = true
    }

    // MARK: Keys on the levers

    override func keyDown(with event: NSEvent) {
        if moreFocused {
            switch event.keyCode {
            case 36, 76, 49: return openMore() // Return, Enter, Space
            case 53: return onClose() // Esc
            case 125, 123, 124: return // Down, Left, Right: nothing past it
            case 126, 48: // Up, Tab, Shift-Tab: back among the levers (Tab comes round to the first)
                moreFocused = false
                return levers.move(event.keyCode == 48 && !event.modifierFlags.contains(.shift) ? 1 : -1)
            default: moreFocused = false // a letter searches, as from a lever
            }
        }
        let lever = Lever.allCases.first { $0.id == levers.highlighted }
        switch event.keyCode {
        case 126: levers.move(-1) // Up
        case 125: stepLever(1) // Down
        case 48: stepLever(event.modifierFlags.contains(.shift) ? -1 : 1) // Tab, Shift-Tab
        case 36, 76, 49, 124: if let lever, !event.isARepeat || lever == .effort || lever == .mode { act(on: lever, step: 1) } // Return, Enter, Space, Right
        case 123: if let lever, lever == .effort || lever == .mode { act(on: lever, step: -1) } // Left
        case 53: onClose() // Esc
        default:
            // A letter or a digit starts a search of the models.
            let held = event.modifierFlags.intersection([.command, .control, .option])
            guard held.isEmpty, let typed = event.characters, typed.unicodeScalars.count == 1,
                  let scalar = typed.unicodeScalars.first, CharacterSet.alphanumerics.contains(scalar) else { return super.keyDown(with: event) }
            unfold(.models, seed: typed)
        }
    }
}
