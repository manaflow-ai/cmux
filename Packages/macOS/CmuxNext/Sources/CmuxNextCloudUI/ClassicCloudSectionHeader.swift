import AppKit
import CmuxNextDesign

/// Classic's Cloud Machines header over the list: it folds the machines, counts them against the plan, refreshes them, and
/// makes one from its + under the pointer.
final class ClassicCloudSectionHeader: NSView {
    static let height: CGFloat = 26

    var onFold: (() -> Void)?
    var onRefresh: (() -> Void)?
    var onNew: (() -> Void)?
    private let button = ClassicCloudPressButton(label: ClassicCloudStrings.cloudMachines)
    private let chevron = NSImageView(), icon = NSImageView()
    private let title = NSTextField(labelWithString: ClassicCloudStrings.cloudMachines), count = NSTextField(labelWithString: "")
    private let refresh = ClassicCloudPressButton(label: ClassicCloudStrings.refresh, image: .icon(symbol: "arrow.clockwise", size: 11))
    private let spinner = StatusIndicatorView.spinner()
    private let add = ClassicCloudPressButton(label: ClassicCloudStrings.newMachine, image: .icon(symbol: "plus", size: 12))

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        button.setAccessibilityIdentifier("cmux.classicCloud.section")
        refresh.setAccessibilityIdentifier("cmux.classicCloud.refresh")
        add.setAccessibilityIdentifier("cmux.classicCloud.section.new")
        refresh.themedToolTip = ClassicCloudStrings.refresh
        add.themedToolTip = ClassicCloudStrings.newMachine
        icon.image = .icon(symbol: "cloud", size: 14)
        add.isHidden = true
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        button.onPress = { [weak self] in self?.onFold?() }
        button.onHover = { [weak self] in self?.add.isHidden = !$0 }
        refresh.onPress = { [weak self] in self?.onRefresh?() }
        add.onPress = { [weak self] in self?.onNew?() }
        for view in [chevron, icon, title, count] {
            view.translatesAutoresizingMaskIntoConstraints = false
            button.addSubview(view)
        }
        spinner.translatesAutoresizingMaskIntoConstraints = false
        for view in [button, refresh, spinner, add] { addSubview(view) }
        let slot = ClassicCloudRowList.slot
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Self.height),
            button.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Metrics.space2),
            button.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Metrics.space2),
            button.topAnchor.constraint(equalTo: topAnchor), button.bottomAnchor.constraint(equalTo: bottomAnchor),
            chevron.leadingAnchor.constraint(equalTo: button.leadingAnchor),
            chevron.widthAnchor.constraint(equalToConstant: slot), chevron.heightAnchor.constraint(equalToConstant: slot),
            icon.leadingAnchor.constraint(equalTo: chevron.trailingAnchor, constant: ClassicCloudRowList.chevronGap),
            icon.widthAnchor.constraint(equalToConstant: slot), icon.heightAnchor.constraint(equalToConstant: slot),
            title.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: ClassicCloudRowList.iconGap),
            count.leadingAnchor.constraint(equalTo: title.trailingAnchor, constant: Metrics.space2),
            count.firstBaselineAnchor.constraint(equalTo: title.firstBaselineAnchor),
            refresh.leadingAnchor.constraint(equalTo: count.trailingAnchor, constant: Metrics.space1),
            refresh.trailingAnchor.constraint(lessThanOrEqualTo: add.leadingAnchor),
            spinner.centerXAnchor.constraint(equalTo: refresh.centerXAnchor), spinner.centerYAnchor.constraint(equalTo: centerYAnchor),
            spinner.widthAnchor.constraint(equalToConstant: 12), spinner.heightAnchor.constraint(equalToConstant: 12),
            add.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: -Metrics.space1),
        ] + [chevron, icon, title].map { $0.centerYAnchor.constraint(equalTo: centerYAnchor) }
            + [refresh, add].flatMap { [$0.widthAnchor.constraint(equalToConstant: 20), $0.heightAnchor.constraint(equalToConstant: 20),
                                       $0.centerYAnchor.constraint(equalTo: centerYAnchor)] })
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// `usage` is the count in words, for the pointer and VoiceOver ("2/10" reads as a fraction).
    func show(count text: String, usage: String, isFolded: Bool, isLoading: Bool) {
        count.stringValue = text
        chevron.image = .icon(symbol: isFolded ? "chevron.right" : "chevron.down", size: 11)
        button.themedToolTip = usage.isEmpty ? nil : usage
        button.setAccessibilityLabel([ClassicCloudStrings.cloudMachines, usage.isEmpty ? text : usage].filter { !$0.isEmpty }.joined(separator: ", "))
        refresh.isHidden = isLoading
        spinner.isHidden = !isLoading
        spinner.spin(isLoading)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        menu.addItem(withTitle: ClassicCloudStrings.refresh, action: #selector(refreshPressed), keyEquivalent: "").target = self
        return menu
    }

    @objc private func refreshPressed() { onRefresh?() }

    func applyColors() {
        performWithTheme {
            (title.font, title.textColor) = (Typography.bodyEmphasized, Palette.textPrimary)
            (count.font, count.textColor) = (Typography.captionDigits, Palette.textTertiary)
            chevron.contentTintColor = Palette.textTertiary
            for view in [refresh, add] { view.contentTintColor = Palette.textSecondary }
            icon.contentTintColor = Palette.textSecondary
        }
    }
}
