import AppKit
import CmuxNextDesign

/// What a machine may reach: the mode, and for an allowlist its quick-add groups, domains, IP ranges and DNS. The New Machine
/// dialog's allowlist and a machine's Network… both edit here.
final class ClassicCloudNetworkCard: ClassicCloudCard {
    private(set) var policy: ClassicCloudNetworkPolicy
    private let catalog: ClassicCloudNetworkCatalog
    private lazy var modePopup = Self.popup(ClassicCloudStrings.network, identifier: "cmux.classicCloud.network.mode", target: self, action: #selector(pickMode))
    private var presetBoxes: [ThemedCheckbox] = []
    private let domainField = ClassicCloudCard.field("api.example.com", label: ClassicCloudStrings.domains, identifier: "cmux.classicCloud.network.domain")
    private let rangeField = ClassicCloudCard.field("203.0.113.0/24", label: ClassicCloudStrings.ranges, identifier: "cmux.classicCloud.network.range")
    private let portField = ClassicCloudCard.field(ClassicCloudStrings.port, label: ClassicCloudStrings.port, identifier: "cmux.classicCloud.network.port")
    private let transportPopup = ClassicCloudCard.popup(ClassicCloudStrings.port, identifier: "cmux.classicCloud.network.transport")
    private lazy var addDomainButton = Self.addButton(self, #selector(addDomain))
    private lazy var addRangeButton = Self.addButton(self, #selector(addRange))
    private lazy var dnsBox = ThemedCheckbox(checkboxWithTitle: ClassicCloudStrings.allowDNS, target: self, action: #selector(toggleDNS))
    private let entries = ClassicCloudRowList()
    private let noteLabel = ClassicCloudCard.label("", font: Typography.caption, ink: .secondary, lines: 3)

    init(title: String, policy: ClassicCloudNetworkPolicy, catalog: ClassicCloudNetworkCatalog, applied: ClassicCloudNetworkState.Applied? = nil, openPage: @escaping (URL) -> Void) {
        (self.policy, self.catalog) = (policy, catalog)
        super.init(title: title, identifier: "cmux.classicCloud.network")
        for mode in ClassicCloudNetworkPolicy.Mode.allCases { modePopup.addItem(withTitle: ClassicCloudStrings.networkMode(mode)) }
        for transport in ["TCP", "UDP"] { transportPopup.addItem(withTitle: transport) }
        addRow(ClassicCloudStrings.access, [modePopup, info(ClassicCloudStrings.isolation, ClassicCloudStrings.isolationHelp, page: "https://cmux.com/docs/cloud-security", open: openPage)])

        presetBoxes = catalog.presets.enumerated().map { index, preset in
            let box = ThemedCheckbox(checkboxWithTitle: preset.label, target: self, action: #selector(togglePreset))
            box.tag = index
            box.themedToolTip = preset.domains.joined(separator: "\n")
            return box
        }
        for start in stride(from: 0, to: presetBoxes.count, by: 2) {
            let pair = Array(presetBoxes[start..<min(start + 2, presetBoxes.count)])
            pair.first?.widthAnchor.constraint(equalToConstant: 170).isActive = true
            addRow(start == 0 ? ClassicCloudStrings.quickAdd : "", pair)
        }
        addRow(ClassicCloudStrings.domains, [Self.box(domainField), addDomainButton], fills: true)
        addRow(ClassicCloudStrings.ranges, [Self.box(rangeField), Self.box(portField, width: 60), transportPopup, addRangeButton], fills: true)
        domainField.target = self
        domainField.action = #selector(addDomain)
        rangeField.target = self
        rangeField.action = #selector(addRange)
        add(list())
        addRow("", [dnsBox])
        dnsBox.themedToolTip = ClassicCloudStrings.allowDNSHelp
        // Three lines of room always, so a refused entry moves nothing.
        noteLabel.heightAnchor.constraint(equalToConstant: ceil(NSLayoutManager().defaultLineHeight(for: Typography.caption)) * 3).isActive = true
        add(noteLabel)
        let state = Self.label(ClassicCloudStrings.networkState(applied?.state) ?? "", font: Typography.caption, ink: applied?.state == "failed" ? .danger : .secondary)
        finish(accept: ClassicCloudStrings.save, leading: [state])
        acceptButton?.themedToolTip = ClassicCloudStrings.networkLive
        show(problem: applied?.state == "failed" ? applied?.error ?? ClassicCloudStrings.networkNotApplied : nil)
    }

    /// An entry typed and not yet added is added by Save, or keeps the dialog open with its problem.
    override func accepts() -> Bool {
        guard policy.mode == .allowlist else { return true }
        addDomain()
        guard domainField.stringValue.isEmpty else { return false }
        addRange()
        return rangeField.stringValue.isEmpty
    }

    override var firstField: NSView? { policy.mode == .allowlist ? domainField : nil }

    private static func addButton(_ target: AnyObject, _ action: Selector) -> CmuxDialogButtonView {
        let button = CmuxDialogButtonView(CmuxDialogButton(id: "add", title: ClassicCloudStrings.add, role: .normal), hint: nil, quiet: true, target: target, action: action)
        button.setContentHuggingPriority(.required, for: .horizontal)
        return button
    }

    /// The listed domains and ranges, in a band that scrolls; a click on one removes it.
    private func list() -> NSView {
        entries.onPress = { [weak self] in self?.remove($0) }
        let scroll = OverlayScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        SystemScrollers.followThin(scroll)
        entries.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = entries
        NSLayoutConstraint.activate([
            scroll.heightAnchor.constraint(equalToConstant: 4 * ClassicCloudRowList.rowHeight),
            entries.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            entries.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            entries.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
        ])
        return scroll
    }

    // MARK: Drawing the policy

    private func show(problem: String? = nil) {
        let isList = policy.mode == .allowlist
        modePopup.selectItem(at: ClassicCloudNetworkPolicy.Mode.allCases.firstIndex(of: policy.mode) ?? 0)
        for (box, preset) in zip(presetBoxes, catalog.presets) {
            box.state = policy.presets.contains(preset.id) ? .on : .off
        }
        dnsBox.state = policy.allowDns ? .on : .off
        for control in presetBoxes + [domainField, rangeField, portField, transportPopup, addDomainButton, addRangeButton, dnsBox] as [NSControl] { control.isEnabled = isList }
        entries.show(isList ? policy.domains.map { .init(id: "d:\($0)", title: $0, detail: ClassicCloudStrings.remove) }
            + policy.ranges.map { .init(id: "r:\($0.title)", title: $0.title, detail: ClassicCloudStrings.remove) } : [])
        noteLabel.stringValue = problem ?? note
        noteLabel.ink = problem == nil ? .secondary : .danger
    }

    private var note: String {
        let detail = ClassicCloudStrings.networkModeDetail(policy.mode)
        guard policy.mode != .full, let required = catalog.requiredDomains, !required.isEmpty else { return detail }
        return detail + " " + ClassicCloudStrings.alwaysAllowed(ListFormatter.localizedString(byJoining: required))
    }

    // MARK: Edits

    @objc private func pickMode() {
        policy.mode = ClassicCloudNetworkPolicy.Mode.allCases[max(0, modePopup.indexOfSelectedItem)]
        show()
    }

    @objc private func togglePreset(_ box: ThemedCheckbox) {
        let id = catalog.presets[box.tag].id
        policy.presets.removeAll { $0 == id }
        if box.state == .on { policy.presets.append(id) }
        show()
    }

    @objc private func toggleDNS() {
        policy.allowDns = dnsBox.state == .on
        show()
    }

    @objc private func addDomain() {
        guard !domainField.stringValue.isEmpty else { return }
        let problem = policy.add(domain: domainField.stringValue)
        if problem == nil { domainField.stringValue = "" }
        show(problem: problem)
    }

    @objc private func addRange() {
        guard !rangeField.stringValue.isEmpty else { return }
        let problem = policy.add(range: rangeField.stringValue, port: portField.stringValue, transport: transportPopup.indexOfSelectedItem == 1 ? "udp" : "tcp")
        if problem == nil { (rangeField.stringValue, portField.stringValue) = ("", "") }
        show(problem: problem)
    }

    private func remove(_ entry: String) {
        policy.domains.removeAll { "d:\($0)" == entry }
        policy.ranges.removeAll { "r:\($0.title)" == entry }
        show()
    }
}
