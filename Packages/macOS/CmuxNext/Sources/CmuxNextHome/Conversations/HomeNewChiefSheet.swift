public import AppKit
public import CmuxHomeCore
import CmuxNextDesign
public import CmuxNextHomeModel

/// "New Chief…": a name for another Chief, the engine it runs on (Claude, Codex or UniiChat, ``ChiefBackend``) and,
/// for an engine the cloud runs, where it runs (``Place``); the Chief gets its own conversation. The host's
/// `onCreate` makes it where the engine needs it (``ChiefBackend/createsOnThisMac``): Claude's on the cloud
/// `chief.create` unless the person picks its own Cloud machine (``onCreateOnMachine``) or this Mac
/// (``onCreateOnThisMac``).
///
/// A form of labelled rows, as a macOS dialog lays one out: Name, Backend and Runs On, each label trailing beside its
/// control, the engine's note under the last row. The three places are one choice, so they are one popup (they were
/// two check boxes that unchecked each other; the user, 2026-12-04: "crude checkboxes").
public final class HomeNewChiefSheet: HomeSheetController, NSTextFieldDelegate {
    /// Where a cloud engine's Chief runs.
    enum Place: String, CaseIterable {
        /// The cloud `chief.create` (``onCreate``), the default.
        case cloud
        /// A Cloud machine of its own (``onCreateOnMachine``).
        case ownMachine
        /// This Mac's Chief owner (``onCreateOnThisMac``).
        case thisMac

        var title: String {
            switch self {
            case .cloud: HomeConversationStrings.chiefPlaceCloud
            case .ownMachine: HomeConversationStrings.chiefPlaceOwnMachine
            case .thisMac: HomeConversationStrings.chiefPlaceThisMac
            }
        }
    }

    public var onCreate: (String, ChiefBackend) async -> HomeComposeOutcome = { _, _ in .offline }
    /// With this set, a cloud engine's Chief can instead run on a Cloud machine of its own (``Place/ownMachine``):
    /// the host gets the name and this sheet's start key, the same on every Create, so a retry finishes the first start.
    public var onCreateOnMachine: ((String, String) async -> HomeComposeOutcome)? {
        didSet { showChoices() }
    }
    /// This sheet's one machine start (``onCreateOnMachine``).
    let machineKey = UUID().uuidString.lowercased()
    /// With this set, a cloud engine's Chief (Claude) can instead be made on this Mac's Chief owner
    /// (``Place/thisMac``, not the default): the host gets the name and the engine.
    public var onCreateOnThisMac: ((String, ChiefBackend) async -> HomeComposeOutcome)? {
        didSet { showChoices() }
    }
    let name = HomeSheetController.field(placeholder: HomeConversationStrings.chiefName, identifier: "cmux.home.chief.name")
    let backend = ThemedPopUpButton(frame: .zero, pullsDown: false)
    /// Where the Chief runs; its row shows only while the chosen engine has more than one place.
    let place = ThemedPopUpButton(frame: .zero, pullsDown: false)
    /// The chosen engine's one-line note (``ChiefBackend/hint``); hidden when it has none.
    let backendHint = ThemedLabel(wrappingLabelWithString: "")
    /// The form's rows (``Row``), so a row hides as a whole.
    let form = NSGridView()
    static let maxLength = 100

    /// The form's rows, top to bottom.
    enum Row: Int {
        case name, backend, place, hint
    }

    public init() {
        super.init(title: HomeConversationStrings.chiefTitle, primary: HomeConversationStrings.chiefCreate)
    }

    override func addContent(to stack: NSStackView) {
        let body = ThemedLabel(wrappingLabelWithString: HomeConversationStrings.chiefBody)
        body.font = Typography.cardBody
        body.ink = .secondary
        body.preferredMaxLayoutWidth = Self.contentWidth
        stack.addArrangedSubview(body)

        name.delegate = self
        // The row's label names the field; the placeholder asks for it.
        name.placeholderString = HomeConversationStrings.chiefNamePlaceholder
        let nameBox = ThemedFieldBox(field: name, height: Metrics.controlHeight)
        for choice in ChiefBackend.official {
            backend.addItem(withTitle: choice.title)
            backend.lastItem?.representedObject = choice.id
        }
        backend.selectItem(at: 0)
        backend.target = self
        backend.action = #selector(backendChanged(_:))
        backend.setAccessibilityLabel(HomeConversationStrings.chiefBackend)
        backend.setAccessibilityIdentifier("cmux.home.chief.backend")
        place.setAccessibilityLabel(HomeConversationStrings.chiefPlace)
        place.setAccessibilityIdentifier("cmux.home.chief.place")
        backendHint.font = Typography.cardCaption
        backendHint.ink = .secondary
        backendHint.setAccessibilityIdentifier("cmux.home.chief.backendHint")

        let rows: [(String?, NSView)] = [
            (HomeConversationStrings.chiefName, nameBox),
            (HomeConversationStrings.chiefBackend, backend),
            (HomeConversationStrings.chiefPlace, place),
            (nil, backendHint),
        ]
        for (label, control) in rows {
            form.addRow(with: [label.map(Self.rowLabel) ?? NSGridCell.emptyContentView, control])
        }
        form.columnSpacing = Metrics.space4
        form.rowSpacing = Metrics.space4
        form.rowAlignment = .none
        form.column(at: 0).xPlacement = .trailing
        form.column(at: 1).xPlacement = .leading
        for index in 0..<form.numberOfRows { form.row(at: index).yPlacement = .center }
        form.cell(for: nameBox)?.xPlacement = .fill
        form.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(form)
        stack.setCustomSpacing(Metrics.space6, after: body)
        NSLayoutConstraint.activate([
            form.widthAnchor.constraint(equalToConstant: Self.contentWidth),
            // The popups share one width, the engine's widest title or the place's.
            place.widthAnchor.constraint(equalTo: backend.widthAnchor),
            backend.widthAnchor.constraint(greaterThanOrEqualToConstant: 180),
        ])
        backendHint.preferredMaxLayoutWidth = Self.contentWidth - Self.labelColumnWidth(rows.compactMap(\.0)) - Metrics.space4
        showChoices()
    }

    /// A row's label: the control's name, trailing beside it, in the dialog's body size.
    private static func rowLabel(_ text: String) -> NSView {
        let label = ThemedLabel(labelWithString: text)
        label.font = Typography.cardBody
        label.ink = .secondary
        label.alignment = .right
        return label
    }

    /// The widest of `labels` as ``rowLabel(_:)`` draws them.
    private static func labelColumnWidth(_ labels: [String]) -> CGFloat {
        labels.map { ceil(($0 as NSString).size(withAttributes: [.font: Typography.cardBody]).width) + 4 }.max() ?? 0
    }

    override var initialResponder: NSView? { name }

    public override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(name)
    }

    var trimmed: String { name.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }
    override var canSubmit: Bool { !trimmed.isEmpty && trimmed.count <= Self.maxLength }

    /// The engine the popup has chosen (Claude until another is picked).
    var chosenBackend: ChiefBackend {
        (backend.selectedItem?.representedObject as? String).flatMap(ChiefBackend.init(id:)) ?? .claude
    }

    /// Where the Chief runs: the place popup's choice while its row shows, else the cloud.
    var chosenPlace: Place {
        guard !form.row(at: Row.place.rawValue).isHidden else { return .cloud }
        return (place.selectedItem?.representedObject as? String).flatMap(Place.init(rawValue:)) ?? .cloud
    }

    /// The places the chosen engine can run in with this host: none for an engine whose Chiefs are this Mac's.
    var places: [Place] {
        guard !chosenBackend.createsOnThisMac else { return [] }
        return Place.allCases.filter { place in
            switch place {
            case .cloud: true
            case .ownMachine: onCreateOnMachine != nil
            case .thisMac: onCreateOnThisMac != nil
            }
        }
    }

    /// Picks `choice` in the place popup (the person's pick; tests).
    func select(_ choice: Place) {
        if let item = place.itemArray.first(where: { $0.representedObject as? String == choice.rawValue }) { place.select(item) }
    }

    override func submit() {
        let chosen = trimmed
        let engine = chosenBackend
        switch chosenPlace {
        case .ownMachine:
            if let onMachine = onCreateOnMachine {
                let key = machineKey
                return run { await onMachine(chosen, key) }
            }
        case .thisMac:
            if let onThisMac = onCreateOnThisMac {
                return run { await onThisMac(chosen, engine) }
            }
        case .cloud:
            break
        }
        let create = onCreate
        run { await create(chosen, engine) }
    }

    @objc private func backendChanged(_ sender: NSPopUpButton) { showChoices() }

    /// The engine's note and the places it offers; a place still offered stays picked, else the cloud is.
    private func showChoices() {
        // Before the form has its rows (a host wired before the view loaded): `addContent` shows them.
        guard form.numberOfRows > Row.hint.rawValue else { return }
        let hint = chosenBackend.hint
        backendHint.stringValue = hint ?? ""
        backendHint.isHidden = hint == nil
        form.row(at: Row.hint.rawValue).isHidden = hint == nil
        let offered = places
        let picked = (place.selectedItem?.representedObject as? String).flatMap(Place.init(rawValue:)) ?? .cloud
        place.removeAllItems()
        for choice in offered {
            place.addItem(withTitle: choice.title)
            place.lastItem?.representedObject = choice.rawValue
        }
        select(offered.contains(picked) ? picked : .cloud)
        form.row(at: Row.place.rawValue).isHidden = offered.count < 2
    }

    public func controlTextDidChange(_ notification: Notification) { refreshPrimary() }
}
