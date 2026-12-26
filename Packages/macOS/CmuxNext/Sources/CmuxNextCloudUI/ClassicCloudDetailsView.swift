import AppKit
import CmuxNextDesign

/// The tabs under a connected machine's workspaces, as classic cmux had them: Ports, Terminals, Displays and Resources, each
/// with its count. One is open at a time; a click on the open one closes it.
final class ClassicCloudDetailsView: NSStackView {
    nonisolated enum Tab: String, CaseIterable, Sendable { case ports, terminals, displays, resources }

    nonisolated struct Content: Equatable, Sendable {
        nonisolated struct Terminal: Identifiable, Equatable, Sendable { let id, name, workspace: String }
        nonisolated struct Gauge: Equatable, Sendable { let title, value: String }

        var open: Tab?
        var ports: [Int] = []
        var portsPhase = ClassicCloudMachineInspection.Phase.idle
        var terminals: [Terminal] = []
        /// The machine's desktops by number.
        var displays: [Int] = []
        var displaysPhase = ClassicCloudMachineInspection.Phase.idle
        /// Only a desktop machine starts displays.
        var canStartDisplay = false
        var isStartingDisplay = false
        var gauges: [Gauge] = []
        var gaugesPhase = ClassicCloudMachineInspection.Phase.idle

        /// The tab's count; nil while it is not known.
        func count(_ tab: Tab) -> Int? {
            switch tab {
            case .ports: portsPhase == .read || !ports.isEmpty ? ports.count : nil
            case .terminals: terminals.count
            case .displays: displaysPhase == .read ? displays.count : nil
            case .resources: nil
            }
        }
    }

    /// The create rows' ids in the open tab.
    nonisolated static let newTerminal = "new-terminal", newDisplay = "new-display"

    var onTab: ((Tab) -> Void)? {
        get { strip.onTab }
        set { strip.onTab = newValue }
    }
    let list = ClassicCloudRowList()
    let strip = ClassicCloudTabStrip()
    private(set) var content = Content()
    /// Where the icons of a machine's own rows start: one level in, past the chevron.
    static let indent = Metrics.space4 + ClassicCloudRowList.levelStep + ClassicCloudRowList.slot + ClassicCloudRowList.chevronGap

    init() {
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 0
        for view in [strip, list] {
            addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        }
        show(content)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func show(_ next: Content) {
        content = next
        strip.show(open: next.open, counts: Dictionary(uniqueKeysWithValues: Tab.allCases.compactMap { tab in next.count(tab).map { (tab, $0) } }))
        list.show(Self.items(next))
        list.isHidden = next.open == nil
        applyColors()
    }

    /// The open tab's rows, or the line that says why there are none.
    static func items(_ content: Content) -> [ClassicCloudRowList.Item] {
        func line(_ text: String) -> ClassicCloudRowList.Item { .init(id: "line", title: text, indent: indent, isPressable: false, isQuiet: true) }
        func create(_ id: String, _ title: String) -> ClassicCloudRowList.Item {
            .init(id: id, title: title, icon: "plus", indent: indent, identifier: "cmux.classicCloud.\(id)", isQuiet: true)
        }
        switch content.open {
        case nil: return []
        case .ports:
            guard content.ports.isEmpty else {
                return content.ports.map { .init(id: String($0), title: ":\($0)", icon: "network", indent: indent, identifier: "cmux.classicCloud.port.\($0)") }
            }
            switch content.portsPhase {
            case .idle, .reading: return [line(ClassicCloudStrings.readingPorts)]
            case .read: return [line(ClassicCloudStrings.noPorts)]
            case .failed: return [line(ClassicCloudStrings.portsFailed)]
            }
        case .terminals:
            let rows: [ClassicCloudRowList.Item] = content.terminals.map {
                .init(id: $0.id, title: $0.name, detail: $0.workspace, icon: "terminal", indent: indent, identifier: "cmux.classicCloud.terminal.\($0.id)")
            }
            return [create(newTerminal, ClassicCloudStrings.newTerminal)] + (rows.isEmpty ? [line(ClassicCloudStrings.noTerminals)] : rows)
        case .displays:
            let rows: [ClassicCloudRowList.Item] = content.displays.map {
                .init(id: String($0), title: ClassicCloudStrings.display($0), icon: "display", indent: indent, identifier: "cmux.classicCloud.display.\($0)")
            }
            if content.isStartingDisplay { return rows + [line(ClassicCloudStrings.startingDisplay)] }
            return (content.canStartDisplay ? [create(newDisplay, ClassicCloudStrings.newDisplay)] : []) + (rows.isEmpty ? [line(ClassicCloudStrings.noDisplays)] : rows)
        case .resources:
            guard content.gauges.isEmpty else {
                return content.gauges.map { .init(id: $0.title, title: $0.title, detail: $0.value, indent: indent, isPressable: false) }
            }
            return [line(content.gaugesPhase == .failed ? ClassicCloudStrings.gaugesFailed : ClassicCloudStrings.readingGauges)]
        }
    }

    func applyColors() {
        strip.applyColors()
        list.applyColors()
    }
}
