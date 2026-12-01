import AppKit
public import CmuxNextActions
import CmuxNextDesign
import CmuxNextHomeModel

/// One Cloud machine the card's Computer picker offers (cmux issue 36047).
public nonisolated struct HomeChiefCloudComputer: Equatable, Sendable {
    /// The Cloud machine id (`cmux cloud list-machines`' `machine_id`).
    public var id: String
    /// The machine's name, as the sidebar shows it.
    public var title: String

    public init(id: String, title: String) {
        self.id = id
        self.title = title
    }

    /// engine.json's `computer` for this machine, the `--target` its Cloud actions take.
    public var target: String { "machine:\(id)" }
}

/// The Computer row (cmux issue 36047): where a Chief of this Mac does computer use. "This Mac"
/// (the default) or one of the account's Cloud machines, which the brain saves in engine.json
/// (`chief.engine.set computer`) and names in each turn, so the Chief drives that machine's desktop
/// instead of this Mac's. A Cloud or paired-server Chief has no row: its computer is its own.
extension HomeChiefSettingsView {
    /// The picker's last item: makes a Cloud machine (the app's own create card, which asks first).
    static let newComputerTag = 1

    func addComputerRow() {
        computerRow.orientation = .vertical
        computerRow.alignment = .leading
        computerRow.spacing = Metrics.space2
        computerRow.setAccessibilityIdentifier("cmux.home.chief.computerRow")
        computerRow.addArrangedSubview(Self.sectionHeader(HomeEngineStrings.computerSection))
        computerPicker.target = self
        computerPicker.action = #selector(pickedComputer(_:))
        computerPicker.font = Typography.body
        computerPicker.setAccessibilityLabel(HomeEngineStrings.computerRow)
        computerPicker.setAccessibilityIdentifier("cmux.home.chief.computer")
        let row = Self.row(HomeEngineStrings.computerRow, computerPicker)
        computerRow.addArrangedSubview(row)
        computerNote.preferredMaxLayoutWidth = Self.width - 2 * Self.inset
        computerRow.addArrangedSubview(computerNote)
        computerRow.addArrangedSubview(computerDesktop)
        computerDesktop.setAccessibilityIdentifier("cmux.home.chief.computerDesktop")
        addFullWidth(computerRow)
        row.widthAnchor.constraint(equalTo: computerRow.widthAnchor).isActive = true
        gap(after: computerRow)
        // The Chief has one computer, its own: another is a thing to ask it for, so the row stays off screen
        // and only carries what the card reads (`attachedMachine`).
        computerRow.isHidden = true
        showComputer(nil)
    }

    /// Fills the picker for `computer` (engine.json's `machine:<id>`, nil: this Mac). A machine the
    /// list no longer has (deleted, or the list still loading) stays shown by its id. Items are added
    /// as menu items, never by title: two machines may share a name (`addItem(withTitle:)` keeps one).
    /// Rust's `chief_settings.computerItems`.
    func showComputer(_ computer: String?) {
        shownComputer = computer
        let picker = HomeChiefCardRules.computerItems(computer, machines: cloudComputers())
        let menu = NSMenu()
        for entry in picker.items {
            guard entry.kind == "item" else { menu.addItem(.separator()); continue }
            let item = NSMenuItem(title: entry.title ?? "", action: nil, keyEquivalent: "")
            item.representedObject = entry.target
            item.tag = entry.new == true ? Self.newComputerTag : 0
            menu.addItem(item)
        }
        computerPicker.menu = menu
        computerPicker.selectItem(at: picker.selected)
        computerNote.stringValue = picker.cloud ? HomeEngineStrings.computerCloudNote : HomeEngineStrings.computerMacNote
        // Show Desktop opens a Cloud machine's; the Chief's own computer shows in its profile's Computer tab.
        let machine = attachedMachine != nil
        if computerDesktop.isHidden == machine { computerDesktop.isHidden = !machine }
        onComputerShown()
    }

    /// The Cloud machine id the Chief uses as its computer (engine.json's `machine:<id>`); nil: this Mac or its own computer (`chief:<id>`).
    public var attachedMachine: String? {
        struct Request: Encodable { var computer: String? }
        struct Reply: Decodable { var machine: String? }
        let reply: Reply? = try? HomeRules.call("hosted_chief.attachedMachine", Request(computer: shownComputer))
        return reply?.machine
    }

    /// Makes `target` (engine.json's `computer`: the Chief's own computer, `chief:<id>`) the Chief's Computer Use
    /// computer, as a pick in the picker does; true when the brain took it (the picker shows it).
    func attach(_ target: String) async -> Bool {
        await pick("computer", target).value
        return shownComputer == target
    }

    @objc func pickedComputer(_ sender: NSPopUpButton) {
        if sender.selectedItem?.tag == Self.newComputerTag {
            showComputer(shownComputer)
            onNewCloudComputer()
            return
        }
        let picked = sender.selectedItem?.representedObject as? String
        guard picked != shownComputer else { return }
        pick("computer", picked ?? "none")
    }

    /// Offers `machines` (the app's Cloud machine list, read at each refresh) and runs the app's own
    /// Cloud actions through `registry`: New Cloud Computer… is `newCloudMachine` (its create card asks
    /// before anything is made or paid), Show Desktop is `cloudOpenDesktop` (the app's Cloud tunnel).
    public func bindCloudComputers(_ registry: ActionRegistry, machines: @escaping @MainActor () -> [HomeChiefCloudComputer]) {
        cloudComputers = machines
        onNewCloudComputer = { [weak registry] in
            _ = registry?.perform("newCloudMachine", invocation: ActionInvocation(origin: .user))
        }
        onShowComputerDesktop = { [weak registry] machine in
            let target = ActionTargetRef(kind: .machine, id: machine)
            _ = registry?.perform("cloudOpenDesktop", invocation: ActionInvocation(target: target, origin: .user))
        }
    }

    /// Show Desktop: the attached machine's screen, live in a cmux browser (`cloud open-desktop`).
    @objc func showComputerDesktop() {
        guard let machine = attachedMachine else { return }
        onShowComputerDesktop(machine)
    }
}
