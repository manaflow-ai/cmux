import AppKit
import CmuxNextDesign

/// A machine on its way, above the list: its name and a spinner, or a warning and why it failed. Its
/// menu cancels, retries or dismisses it; a click on a failed one shows the whole reason.
final class ClassicCloudCreateRow: NSView {
    nonisolated struct Create: Identifiable, Equatable, Sendable {
        let id, name: String
        var failure: String?
    }

    enum Action: Equatable { case cancel, retry, showError, copyError, refresh, dismiss }

    private(set) var create: Create
    private let act: (Action, String) -> Void
    private let button = ClassicCloudPressButton(label: "")
    private let spinner = StatusIndicatorView.spinner()
    private let warning = NSImageView()
    private let nameLabel = NSTextField(labelWithString: ""), stateLabel = NSTextField(labelWithString: "")

    init(create: Create, act: @escaping (Action, String) -> Void) {
        (self.create, self.act) = (create, act)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityIdentifier("cmux.classicCloud.create")
        warning.image = .icon(symbol: "exclamationmark.triangle.fill", size: 12)
        button.onPress = { [weak self] in if self?.create.failure != nil { self?.send(.showError) } }
        button.menuOnRightClick = { [weak self] in self?.contextMenu() }
        nameLabel.lineBreakMode = .byTruncatingMiddle
        stateLabel.lineBreakMode = .byTruncatingTail
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        stateLabel.setContentCompressionResistancePriority(.init(200), for: .horizontal)
        button.translatesAutoresizingMaskIntoConstraints = false
        addSubview(button)
        for view in [nameLabel, spinner, warning, stateLabel] {
            view.translatesAutoresizingMaskIntoConstraints = false
            button.addSubview(view)
        }
        let nameStart = Metrics.space4 + ClassicCloudRowList.slot + ClassicCloudRowList.chevronGap
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 26),
            button.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Metrics.space2),
            button.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Metrics.space2),
            button.topAnchor.constraint(equalTo: topAnchor), button.bottomAnchor.constraint(equalTo: bottomAnchor),
            nameLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: nameStart),
            stateLabel.trailingAnchor.constraint(lessThanOrEqualTo: button.trailingAnchor, constant: -Metrics.space2),
        ] + [nameLabel, stateLabel].map { $0.centerYAnchor.constraint(equalTo: centerYAnchor) }
            + [spinner, warning].flatMap { [$0.leadingAnchor.constraint(equalTo: nameLabel.trailingAnchor, constant: Metrics.space2),
                                          $0.centerYAnchor.constraint(equalTo: centerYAnchor), $0.widthAnchor.constraint(equalToConstant: 12),
                                          $0.heightAnchor.constraint(equalToConstant: 12),
                                          stateLabel.leadingAnchor.constraint(equalTo: $0.trailingAnchor, constant: Metrics.space2)] })
        show()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func update(_ next: Create) {
        guard next != create else { return }
        create = next
        show()
        applyColors()
    }

    private func show() {
        let failed = create.failure != nil
        nameLabel.stringValue = create.name
        stateLabel.stringValue = create.failure?.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        button.themedToolTip = create.failure ?? ClassicCloudStrings.creating
        button.setAccessibilityLabel("\(create.name), \(create.failure ?? ClassicCloudStrings.creating)")
        warning.isHidden = !failed
        spinner.isHidden = failed
        spinner.spin(!failed)
    }

    func applyColors() {
        performWithTheme {
            (nameLabel.font, nameLabel.textColor) = (Typography.bodyEmphasized, Palette.textPrimary)
            (stateLabel.font, stateLabel.textColor) = (Typography.caption, Palette.textTertiary)
            warning.contentTintColor = .systemOrange
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? { contextMenu() }

    func contextMenu() -> NSMenu {
        let menu = NSMenu()
        let rows: [(String, Action)] = create.failure == nil ? [(ClassicCloudStrings.cancelCreate, .cancel), (ClassicCloudStrings.refresh, .refresh)]
            : [(ClassicCloudStrings.retryCreate, .retry), (ClassicCloudStrings.showError, .showError), (ClassicCloudStrings.copyError, .copyError),
               (ClassicCloudStrings.refresh, .refresh), (ClassicCloudStrings.dismiss, .dismiss)]
        let run = #selector(runItem)
        for (title, action) in rows {
            let item = menu.addItem(withTitle: title, action: run, keyEquivalent: "")
            item.target = self
            item.representedObject = action
        }
        return menu
    }

    @objc private func runItem(_ item: NSMenuItem) {
        if let action = item.representedObject as? Action { send(action) }
    }

    private func send(_ action: Action) { act(action, create.id) }
}
