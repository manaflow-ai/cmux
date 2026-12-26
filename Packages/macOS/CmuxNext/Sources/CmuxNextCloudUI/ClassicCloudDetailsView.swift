import AppKit
import CmuxNextDesign

/// The tabs under a connected machine's workspaces, as classic cmux had them: Ports, Terminals and Resources, each with its
/// count. One is open at a time; a click on the open one closes it.
final class ClassicCloudDetailsView: NSStackView {
    nonisolated enum Tab: String, CaseIterable, Sendable { case ports, terminals, resources }

    nonisolated struct Content: Equatable, Sendable {
        nonisolated struct Terminal: Identifiable, Equatable, Sendable { let id, name, workspace: String }
        nonisolated struct Gauge: Equatable, Sendable { let title, value: String }

        var open: Tab?
        var ports: [Int] = []
        var portsPhase = ClassicCloudMachineInspection.Phase.idle
        var terminals: [Terminal] = []
        var gauges: [Gauge] = []
        var gaugesPhase = ClassicCloudMachineInspection.Phase.idle

        /// The tab's count; nil while it is not known.
        func count(_ tab: Tab) -> Int? {
            switch tab {
            case .ports: portsPhase == .read || !ports.isEmpty ? ports.count : nil
            case .terminals: terminals.count
            case .resources: nil
            }
        }
    }

    var onTab: ((Tab) -> Void)?
    let list = ClassicCloudRowList()
    private(set) var content = Content()
    private let strip = NSStackView()
    private var tabs: [Tab: (button: ClassicCloudPressButton, label: NSTextField)] = [:]
    static let indent: CGFloat = Metrics.space2 + 7 + Metrics.space3

    init() {
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 0
        strip.spacing = Metrics.space1
        strip.edgeInsets = NSEdgeInsets(top: 2, left: Self.indent - Metrics.space2, bottom: 2, right: 0)
        for tab in Tab.allCases { strip.addArrangedSubview(makeTab(tab)) }
        addArrangedSubview(strip)
        addArrangedSubview(list)
        list.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        show(content)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private func makeTab(_ tab: Tab) -> NSView {
        let button = ClassicCloudPressButton(label: ClassicCloudStrings.tab(tab))
        button.onPress = { [weak self] in self?.onTab?(tab) }
        button.setAccessibilityIdentifier("cmux.classicCloud.tab.\(tab.rawValue)")
        let label = NSTextField(labelWithString: "")
        label.translatesAutoresizingMaskIntoConstraints = false
        button.addSubview(label)
        NSLayoutConstraint.activate([
            button.heightAnchor.constraint(equalToConstant: 22),
            label.leadingAnchor.constraint(equalTo: button.leadingAnchor, constant: Metrics.space2),
            label.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: -Metrics.space2),
            label.centerYAnchor.constraint(equalTo: button.centerYAnchor),
        ])
        tabs[tab] = (button, label)
        return button
    }

    func show(_ next: Content) {
        content = next
        for (tab, view) in tabs {
            view.label.stringValue = [ClassicCloudStrings.tab(tab), next.count(tab).map { String($0) }].compactMap(\.self).joined(separator: " ")
            view.button.isSelected = next.open == tab
            view.button.setAccessibilityLabel(view.label.stringValue)
        }
        list.show(Self.items(next))
        list.isHidden = next.open == nil
        applyColors()
    }

    /// The open tab's rows, or the line that says why there are none.
    static func items(_ content: Content) -> [ClassicCloudRowList.Item] {
        func line(_ text: String) -> [ClassicCloudRowList.Item] { [.init(id: "line", title: text, indent: indent, isPressable: false)] }
        switch content.open {
        case nil: return []
        case .ports:
            guard content.ports.isEmpty else {
                return content.ports.map { .init(id: String($0), title: ":\($0)", indent: indent, identifier: "cmux.classicCloud.port.\($0)") }
            }
            switch content.portsPhase {
            case .idle, .reading: return line(ClassicCloudStrings.readingPorts)
            case .read: return line(ClassicCloudStrings.noPorts)
            case .failed: return line(ClassicCloudStrings.portsFailed)
            }
        case .terminals:
            guard !content.terminals.isEmpty else { return line(ClassicCloudStrings.noTerminals) }
            return content.terminals.map { .init(id: $0.id, title: $0.name, detail: $0.workspace, indent: indent, identifier: "cmux.classicCloud.terminal.\($0.id)") }
        case .resources:
            guard content.gauges.isEmpty else {
                return content.gauges.map { .init(id: $0.title, title: $0.title, detail: $0.value, indent: indent, isPressable: false) }
            }
            return line(content.gaugesPhase == .failed ? ClassicCloudStrings.gaugesFailed : ClassicCloudStrings.readingGauges)
        }
    }

    func applyColors() {
        performWithTheme {
            for view in tabs.values {
                view.label.font = Typography.caption
                view.label.textColor = view.button.isSelected ? Palette.textPrimary : Palette.textTertiary
            }
        }
        list.applyColors()
    }
}
