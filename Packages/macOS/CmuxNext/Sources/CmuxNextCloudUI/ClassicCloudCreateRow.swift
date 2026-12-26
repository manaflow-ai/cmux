import AppKit
import CmuxNextDesign

/// A machine on its way, above the list: its name and "Creating…" with Cancel, or why it failed with Retry and Dismiss.
final class ClassicCloudCreateRow: NSView {
    nonisolated struct Create: Identifiable, Equatable, Sendable {
        let id, name: String
        var failure: String?
    }

    enum Action: Equatable { case cancel, retry, dismiss, copyError }

    private(set) var create: Create
    private let act: (Action, String) -> Void
    private let spinner = StatusIndicatorView.spinner()
    private let nameLabel = NSTextField(labelWithString: "")
    private let stateLabel = NSTextField(wrappingLabelWithString: "")
    private let retry = ClassicCloudPressButton(label: ClassicCloudStrings.retryCreate, image: .icon(symbol: "arrow.counterclockwise", size: 13))
    private let close = ClassicCloudPressButton(label: ClassicCloudStrings.cancelCreate, image: .icon(symbol: "xmark", size: 12))

    init(create: Create, act: @escaping (Action, String) -> Void) {
        (self.create, self.act) = (create, act)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityIdentifier("cmux.classicCloud.create")
        nameLabel.lineBreakMode = .byTruncatingTail
        stateLabel.maximumNumberOfLines = 3
        retry.onPress = { [weak self] in self?.send(.retry) }
        close.onPress = { [weak self] in
            guard let self else { return }
            send(self.create.failure == nil ? .cancel : .dismiss)
        }
        for label in [nameLabel, stateLabel] { label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
        for view in [spinner, nameLabel, stateLabel, retry, close] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            spinner.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Metrics.space3),
            spinner.centerYAnchor.constraint(equalTo: nameLabel.centerYAnchor),
            spinner.widthAnchor.constraint(equalToConstant: 12), spinner.heightAnchor.constraint(equalToConstant: 12),
            nameLabel.topAnchor.constraint(equalTo: topAnchor, constant: Metrics.space2),
            nameLabel.leadingAnchor.constraint(equalTo: spinner.trailingAnchor, constant: Metrics.space3),
            nameLabel.trailingAnchor.constraint(lessThanOrEqualTo: retry.leadingAnchor, constant: -Metrics.space2),
            stateLabel.topAnchor.constraint(equalTo: nameLabel.bottomAnchor),
            stateLabel.leadingAnchor.constraint(equalTo: nameLabel.leadingAnchor),
            stateLabel.trailingAnchor.constraint(equalTo: retry.leadingAnchor, constant: -Metrics.space2),
            stateLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Metrics.space2),
            retry.trailingAnchor.constraint(equalTo: close.leadingAnchor),
            close.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Metrics.space2),
        ])
        for button in [retry, close] {
            NSLayoutConstraint.activate([button.widthAnchor.constraint(equalToConstant: 24), button.heightAnchor.constraint(equalToConstant: 24),
                                         button.centerYAnchor.constraint(equalTo: centerYAnchor)])
        }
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
        nameLabel.stringValue = create.name
        stateLabel.stringValue = create.failure ?? ClassicCloudStrings.creating
        toolTip = create.failure
        retry.isHidden = create.failure == nil
        close.setAccessibilityLabel(create.failure == nil ? ClassicCloudStrings.cancelCreate : ClassicCloudStrings.dismiss)
        spinner.isHidden = create.failure != nil
        spinner.spin(create.failure == nil)
    }

    func applyColors() {
        performWithTheme {
            nameLabel.font = Typography.bodyEmphasized
            nameLabel.textColor = Palette.textPrimary
            stateLabel.font = Typography.caption
            stateLabel.textColor = create.failure == nil ? Palette.textTertiary : Palette.danger
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        let rows: [(String, Action)] = create.failure == nil ? [(ClassicCloudStrings.cancelCreate, .cancel)]
            : [(ClassicCloudStrings.retryCreate, .retry), (ClassicCloudStrings.copyError, .copyError), (ClassicCloudStrings.dismiss, .dismiss)]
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
