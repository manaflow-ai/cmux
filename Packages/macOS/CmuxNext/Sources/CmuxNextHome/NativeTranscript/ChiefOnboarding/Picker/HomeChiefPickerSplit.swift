import AppKit
import CmuxNextDesign

/// Layout 3, the split utility sheet: two panes parted by one hairline. The leading pane, on a faint inset tint,
/// answers "who runs the turns and what may they do": the three harnesses the check looks for and then Particle-1,
/// the account and endpoint of the one that shows, and Permissions. The trailing pane answers "which model, how
/// hard": a search field, that harness's models, and Effort as a strip along its base.
///
/// The harness list browses, as a sidebar does: the engine changes only when a model is picked.
///
/// Keys (the search field keeps the keyboard, so a letter searches at any time): Up and Down move in the models and
/// Return picks; Down from the last model goes to the Effort strip, where Left and Right move and Return picks;
/// Left goes to the harnesses, where Up and Down change the harness, Down goes on to Permissions, and Return or
/// Right comes back to the models; Tab goes through every group; Esc closes.
final class HomeChiefPickerSplit: HomeChiefPickerContentView {
    private let pane = NSView()
    private let harnesses = HomeChiefPickerRows()
    private let particle = HomeChiefPickerRows()
    private let account = HomeChiefPickerContentView.makeCaption(HomeChiefOnboardingStrings.account)
    private let accountLines = HomeChiefPickerContentView.makeNote()
    private let permissions = HomeChiefPickerContentView.makeCaption(HomeChiefOnboardingStrings.permissions)
    private let modes = HomeChiefOnboardingSegments()
    private let modeLine = HomeChiefPickerContentView.makeNote()
    private let search = HomeChiefPickerSearchField()
    private let list = HomeChiefPickerList()
    private let effort = HomeChiefPickerContentView.makeCaption(HomeChiefOnboardingStrings.effort)
    private let efforts = HomeChiefOnboardingSegments()
    private let noEffort = HomeChiefPickerContentView.makeReceipt()
    private let divider = HomeChiefPickerContentView.makeHairline()
    private let particleLine = HomeChiefPickerContentView.makeHairline()
    private let accountLine = HomeChiefPickerContentView.makeHairline()
    private let effortLine = HomeChiefPickerContentView.makeHairline()
    /// The harness whose models, account and endpoint show.
    private var browsed: String?
    private var query = ""

    private static let size = NSSize(width: 552, height: 352)
    private static let radius: CGFloat = 16
    /// The rows' and the field's inset from the surface; the surface's radius less it is theirs (8).
    private static let inset: CGFloat = 8
    private static let paneWidth: CGFloat = 212
    private static let strip: CGFloat = 46

    override init(context: HomeChiefPickerContext, ink: HomeChiefOnboardingInk) {
        browsed = context.harness
        super.init(context: context, ink: ink)
        pane.wantsLayer = true
        addSubview(pane)
        for rows in [harnesses, particle] {
            rows.metrics = HomeChiefPickerRowMetrics(rowHeight: 32, inset: Self.inset, pad: 8, radius: Self.radius - Self.inset, markSide: 15,
                                                     reservesCheck: true, sidebar: true)
            rows.onPick = { [weak self] row in
                guard let self, let id = row.mark else { return }
                browsed = id
                refresh()
            }
            addSubview(rows)
        }
        accountLines.maximumNumberOfLines = 4
        search.cornerRadius = Self.radius - Self.inset
        for view in [modes, search, list, efforts] as [NSView] { addSubview(view) }
        noEffort.stringValue = HomeChiefOnboardingStrings.noEffort
        adopt(hairlines: [divider, particleLine, accountLine, effortLine],
              captions: [account, accountLines, permissions, modeLine, effort, noEffort])
        addSubview(more)
        modes.setAccessibilityLabel(HomeChiefOnboardingStrings.permissions)
        efforts.setAccessibilityLabel(HomeChiefOnboardingStrings.effort)
        modes.onPick = { [weak self] value in
            guard let self, let row = self.context.modeRows.first(where: { $0.id == "mode:\(value)" }) else { return }
            pick(row)
        }
        efforts.onPick = { [weak self] value in
            guard let self, let row = self.context.effortRows.first(where: { $0.id == "effort:\(value)" }) else { return }
            pick(row)
        }
        list.rows.onPick = { [weak self] row in self?.pick(row) }
        search.onChange = { [weak self] text in
            guard let self else { return }
            query = text.trimmingCharacters(in: .whitespaces)
            refresh()
            activatePrimaryZone()
            list.rows.highlightDefault()
            list.reveal()
        }
        search.onCommand = { [weak self] command in self?.takeKey(command) ?? false }

        // The keyboard's groups, in Tab's order: the harnesses, Particle-1, Permissions, the models (where it
        // starts), Effort.
        func sidebarZone(_ rows: HomeChiefPickerRows) -> HomeChiefPickerZone {
            let zone = HomeChiefPickerZone.rows(rows, follows: true)
            zone.activate = { [weak self, weak rows] in
                rows?.activate()
                self?.activatePrimaryZone()
                return false
            }
            return zone
        }
        let harnessZone = sidebarZone(harnesses)
        harnessZone.neighbors = [.down: [1, 2], .right: [3]]
        let particleZone = sidebarZone(particle)
        particleZone.neighbors = [.up: [0], .down: [2], .right: [3]]
        let modeZone = HomeChiefPickerZone.segments(modes)
        modeZone.neighbors = [.up: [1, 0], .right: [3], .down: [5]]
        let listZone = HomeChiefPickerZone.rows(list.rows, closes: true, reveal: { [weak list] in list?.reveal() })
        listZone.neighbors = [.left: [0], .down: [4]]
        let effortZone = HomeChiefPickerZone.segments(efforts)
        effortZone.neighbors = [.up: [3], .left: [2]]
        let moreZone = makeMoreZone()
        moreZone.neighbors = [.up: [2, 1, 0], .right: [4, 3]]
        setZones([harnessZone, particleZone, modeZone, listZone, effortZone, moreZone], primary: 3, search: search)
        for (rows, index) in zip([harnesses, particle, list.rows], [0, 1, 3]) {
            rows.onPointer = { [weak self] in self?.pointerTookZone(index) }
        }
    }

    required init?(coder: NSCoder) { nil }

    override var cornerRadius: CGFloat { Self.radius }
    override var preferredSize: NSSize { Self.size }
    override var initialResponder: NSView? { search.field }


    override func refresh() {
        super.refresh()
        let shown = browsed ?? context.harness
        pane.layer?.backgroundColor = ink.inset.cgColor
        // The row of the harness the turns run on carries a check; the one that shows carries the selection.
        let rows = context.harnessRows(browsed: shown).map { row -> HomeChiefPickerRow in
            var row = row
            if row.mark == context.harness { row.glyph = "checkmark" }
            return row
        }
        harnesses.setRows(rows.filter { $0.mark != HomeChiefOnboardingEngine.particle })
        particle.setRows(rows.filter { $0.mark == HomeChiefOnboardingEngine.particle })
        harnesses.applyInk(ink)
        particle.applyInk(ink)
        let lines = context.receiptLines(shown)
        accountLines.stringValue = shown == HomeChiefOnboardingEngine.particle ? lines + "\n" + HomeChiefOnboardingStrings.particleSubtitle : lines
        modes.setItems(context.modeRows.map { (value: String($0.id.dropFirst("mode:".count)), title: $0.title) })
        modes.selected = context.mode.rawValue
        modes.isEnabled = context.canChooseMode
        modes.applyInk(ink, hover: ink.hover)
        modeLine.stringValue = context.modeLine
        search.applyInk(ink)
        let models = query.isEmpty ? shown.map { context.modelRows(harness: $0) } ?? [] : context.groupedRows(query: query)
        list.setRows(models, emptyText: query.isEmpty ? nil : HomeChiefOnboardingStrings.noMatch(query))
        list.applyInk(ink)
        let effortRows = context.effortRows
        efforts.setItems(effortRows.map { (value: String($0.id.dropFirst("effort:".count)), title: $0.title) })
        efforts.selected = context.engine?.effort
        efforts.isEnabled = context.engine?.busy != true
        efforts.applyInk(ink, hover: ink.hover)
        efforts.isHidden = effortRows.isEmpty
        noEffort.isHidden = !effortRows.isEmpty
        keepHighlight()
    }

    override func layout() {
        super.layout()
        let width = bounds.width, height = bounds.height, line = hairline
        let paneWidth = Self.paneWidth, pad: CGFloat = 16
        pane.frame = CGRect(x: 0, y: 0, width: paneWidth, height: height)
        divider.frame = CGRect(x: paneWidth, y: 0, width: line, height: height)

        // The leading pane, top down.
        harnesses.frame = CGRect(x: 0, y: 0, width: paneWidth, height: harnesses.fittingHeight)
        var y = harnesses.frame.maxY - Self.inset / 2
        particleLine.frame = CGRect(x: pad, y: y, width: paneWidth - 2 * pad, height: line)
        particle.frame = CGRect(x: 0, y: y + line - Self.inset / 2, width: paneWidth, height: particle.fittingHeight)
        y = particle.frame.maxY
        accountLine.frame = CGRect(x: pad, y: y, width: paneWidth - 2 * pad, height: line)
        y = place(account, x: pad, y: y + line + 10, width: paneWidth - 2 * pad) + 3
        let lines = accountLines.size(forWidth: paneWidth - 2 * pad)
        accountLines.frame = CGRect(x: pad, y: y, width: paneWidth - 2 * pad, height: ceil(lines.height))
        y = place(permissions, x: pad, y: accountLines.frame.maxY + 14, width: paneWidth - 2 * pad) + 5
        modes.frame = CGRect(x: pad, y: y, width: min(modes.fittingWidth, paneWidth - 2 * pad), height: modes.height)
        let note = modeLine.size(forWidth: paneWidth - 2 * pad)
        modeLine.frame = CGRect(x: pad, y: modes.frame.maxY + 6, width: paneWidth - 2 * pad, height: ceil(note.height))
        // "More Settings…" at the pane's foot, its text on the pane's leading edge.
        more.frame = CGRect(x: pad - 6, y: height - 10 - more.height, width: more.fittingWidth, height: more.height)
        modeLine.isHidden = modeLine.frame.maxY > more.frame.minY - 6

        // The trailing pane: the field, the models, and Effort along the base.
        let x = paneWidth + line, room = width - x
        search.frame = CGRect(x: x + Self.inset, y: Self.inset, width: room - 2 * Self.inset, height: 30)
        let stripTop = height - Self.strip
        list.frame = CGRect(x: x, y: search.frame.maxY + 2, width: room, height: max(0, stripTop - search.frame.maxY - 2))
        effortLine.frame = CGRect(x: x, y: stripTop, width: room, height: line)
        let mid = stripTop + Self.strip / 2
        let captionHeight = ceil(effort.naturalSize.height), captionWidth = ceil(effort.naturalSize.width)
        effort.frame = CGRect(x: x + pad, y: (mid - captionHeight / 2).rounded(), width: captionWidth, height: captionHeight)
        let most = room - 2 * pad - captionWidth - 10
        let stripWidth = min(efforts.fittingWidth, most)
        efforts.frame = CGRect(x: width - pad + 4 - stripWidth, y: (mid - efforts.height / 2).rounded(), width: stripWidth, height: efforts.height)
        let noteHeight = ceil(noEffort.naturalSize.height), noteWidth = min(ceil(noEffort.naturalSize.width), most)
        noEffort.frame = CGRect(x: width - pad - noteWidth, y: (mid - noteHeight / 2).rounded(), width: noteWidth, height: noteHeight)
    }
}
