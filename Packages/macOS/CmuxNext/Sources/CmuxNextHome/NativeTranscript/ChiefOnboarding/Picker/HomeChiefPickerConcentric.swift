import AppKit
import CmuxNextDesign

/// Layout 1, the concentric pill-morph panel. Its search capsule is the model pill grown wide: the same capsule,
/// with the running harness's mark at its leading end, concentric with the panel's corner. Under the capsule: a 46 point rail of harness marks, each with a dot for its account; the models of the harness the rail
/// shows, searched as you type; and a rail that pairs Reasoning with Permissions. One line at the base says where
/// the credential comes from and where the turns go. Hairlines part the regions; nothing is a card on the glass.
///
/// The rail browses: it changes which harness's models show, and the engine changes only when a model is picked.
///
/// Keys (the search field keeps the keyboard, so a letter searches at any time): Up and Down move in the models;
/// Left goes to the rail, where Up and Down change the harness and Return or Right comes back to its models; Right
/// goes to Reasoning, and Down from there to Permissions; Tab goes through the four; Return picks; Esc closes.
final class HomeChiefPickerConcentric: HomeChiefPickerContentView {
    private let search = HomeChiefPickerSearchField()
    private let rail = HomeChiefPickerRows()
    private let list = HomeChiefPickerList()
    private let efforts = HomeChiefPickerRows()
    private let modes = HomeChiefPickerRows()
    private let reasoning = HomeChiefPickerContentView.makeCaption(HomeChiefOnboardingStrings.reasoning)
    private let permissions = HomeChiefPickerContentView.makeCaption(HomeChiefOnboardingStrings.permissions)
    private let noEffort = HomeChiefPickerContentView.makeNote(HomeChiefOnboardingStrings.noEffort)
    private let modeLine = HomeChiefPickerContentView.makeNote()
    private let receipt = HomeChiefPickerContentView.makeReceipt()
    private let dot = NSView()
    private let topLine = HomeChiefPickerContentView.makeHairline()
    private let railLine = HomeChiefPickerContentView.makeHairline()
    private let sideLine = HomeChiefPickerContentView.makeHairline()
    private let midLine = HomeChiefPickerContentView.makeHairline()
    private let baseLine = HomeChiefPickerContentView.makeHairline()
    /// The harness whose models show.
    private var browsed: String?
    private var query = ""

    private static let size = NSSize(width: 484, height: 344)
    private static let radius: CGFloat = 22
    /// The capsule's inset from the surface: the surface's radius less it is the capsule's own (16).
    private static let inset: CGFloat = 6
    private static let capsule: CGFloat = 32
    private static let railWidth: CGFloat = 46
    private static let sideWidth: CGFloat = 168
    private static let base: CGFloat = 30

    override init(context: HomeChiefPickerContext, ink: HomeChiefOnboardingInk) {
        browsed = context.harness
        super.init(context: context, ink: ink)
        search.cornerRadius = Self.radius - Self.inset
        search.leadingPad = 10
        addSubview(search)
        rail.metrics = HomeChiefPickerRowMetrics(rowHeight: 34, inset: 6, pad: 9, radius: 10, markSide: 16, reservesCheck: false, gap: 4, iconOnly: true)
        addSubview(rail)
        addSubview(list)
        for rows in [efforts, modes] {
            rows.metrics = HomeChiefPickerRowMetrics(rowHeight: 26, inset: 4, pad: 8, radius: 7)
            rows.onPick = { [weak self] row in self?.pick(row) }
            addSubview(rows)
        }
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3 // radius-allow: a dot
        addSubview(dot)
        adopt(hairlines: [topLine, railLine, sideLine, midLine, baseLine], captions: [reasoning, permissions, noEffort, modeLine, receipt])
        addSubview(more)
        rail.onPick = { [weak self] row in
            guard let self, let id = row.mark else { return }
            browsed = id
            refresh()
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

        // The keyboard's groups: the rail, the models (where it starts), Reasoning, Permissions.
        let railZone = HomeChiefPickerZone.rows(rail, follows: true)
        railZone.activate = { [weak self, weak rail] in
            rail?.activate()
            self?.activatePrimaryZone()
            return false
        }
        railZone.neighbors = [.right: [1]]
        let listZone = HomeChiefPickerZone.rows(list.rows, closes: true, reveal: { [weak list] in list?.reveal() })
        listZone.neighbors = [.left: [0], .right: [2, 3]]
        let effortZone = HomeChiefPickerZone.rows(efforts)
        effortZone.neighbors = [.left: [1], .down: [3]]
        let modeZone = HomeChiefPickerZone.rows(modes)
        modeZone.neighbors = [.left: [1], .up: [2], .down: [4]]
        let moreZone = makeMoreZone()
        moreZone.neighbors = [.up: [3, 2], .left: [1]]
        setZones([railZone, listZone, effortZone, modeZone, moreZone], primary: 1, search: search)
        for (rows, index) in zip([rail, list.rows, efforts, modes], 0...) {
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
        search.leadingMark = context.harness
        search.applyInk(ink)
        rail.setRows(context.harnessRows(browsed: query.isEmpty ? shown : nil))
        rail.applyInk(ink)
        // A search reads every harness; the rail's harness alone otherwise.
        let rows = query.isEmpty ? shown.map { context.modelRows(harness: $0) } ?? [] : context.groupedRows(query: query)
        list.setRows(rows, emptyText: query.isEmpty ? nil : HomeChiefOnboardingStrings.noMatch(query))
        list.applyInk(ink)
        let effortRows = context.effortRows
        efforts.setRows(effortRows)
        efforts.applyInk(ink)
        efforts.isHidden = effortRows.isEmpty
        noEffort.isHidden = !effortRows.isEmpty
        modes.setRows(context.modeRows)
        modes.applyInk(ink)
        modeLine.stringValue = context.modeLine
        receipt.stringValue = context.receipt(shown)
        dot.layer?.backgroundColor = (shown.map(context.isReady) == true ? ink.switchOn : ink.tertiary).cgColor
        keepHighlight()
    }

    override func layout() {
        super.layout()
        let width = bounds.width, height = bounds.height, line = hairline
        search.frame = CGRect(x: Self.inset, y: Self.inset, width: width - 2 * Self.inset, height: Self.capsule)
        let top = Self.capsule + 2 * Self.inset
        let bottom = height - Self.base
        topLine.frame = CGRect(x: 0, y: top, width: width, height: line)
        baseLine.frame = CGRect(x: 0, y: bottom - line, width: width, height: line)
        let bodyTop = top + line, bodyHeight = max(0, bottom - line - bodyTop)
        rail.frame = CGRect(x: 0, y: bodyTop, width: Self.railWidth, height: bodyHeight)
        railLine.frame = CGRect(x: Self.railWidth, y: bodyTop, width: line, height: bodyHeight)
        let sideX = width - Self.sideWidth
        sideLine.frame = CGRect(x: sideX - line, y: bodyTop, width: line, height: bodyHeight)
        list.frame = CGRect(x: Self.railWidth + line, y: bodyTop, width: max(0, sideX - line - Self.railWidth - line), height: bodyHeight)

        // The side rail: Reasoning over Permissions, their texts on one leading edge.
        let pad: CGFloat = 12
        var y = place(reasoning, x: sideX + pad, y: bodyTop + 10, width: Self.sideWidth - 2 * pad) + 2
        if efforts.isHidden {
            let size = noEffort.size(forWidth: Self.sideWidth - 2 * pad)
            noEffort.frame = CGRect(x: sideX + pad, y: y + 4, width: Self.sideWidth - 2 * pad, height: ceil(size.height))
            y = noEffort.frame.maxY + 8
        } else {
            efforts.frame = CGRect(x: sideX, y: y, width: Self.sideWidth, height: efforts.fittingHeight)
            y = efforts.frame.maxY + 4
        }
        midLine.frame = CGRect(x: sideX + pad, y: y, width: Self.sideWidth - 2 * pad, height: line)
        y = place(permissions, x: sideX + pad, y: y + line + 10, width: Self.sideWidth - 2 * pad) + 2
        modes.frame = CGRect(x: sideX, y: y, width: Self.sideWidth, height: modes.fittingHeight)
        y = modes.frame.maxY + 2
        let noteSize = modeLine.size(forWidth: Self.sideWidth - 2 * pad)
        modeLine.frame = CGRect(x: sideX + pad, y: y, width: Self.sideWidth - 2 * pad, height: ceil(noteSize.height))
        // The mode's line shows only where it has room above the base.
        modeLine.isHidden = modeLine.frame.maxY > bottom - 6

        let mid = bottom + Self.base / 2
        dot.frame = CGRect(x: 14, y: (mid - 3).rounded(), width: 6, height: 6)
        let receiptHeight = ceil(receipt.naturalSize.height)
        let moreX = placeMore(trailing: width - 8, midY: mid)
        receipt.frame = CGRect(x: 27, y: (mid - receiptHeight / 2).rounded(), width: max(0, moreX - 27 - 8), height: receiptHeight)
    }
}
