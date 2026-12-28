import AppKit
import CmuxNextDesign

/// The top of the Cloud v1 pane, as classic drew it: the active team, whose press opens the team menu, and Invite.
final class ClassicCloudHeaderView: NSView {
    nonisolated struct Team: Equatable, Sendable {
        /// Nil: the account has no team, or its teams have not loaded.
        var name: String?
        var isSwitching = false
    }

    static let height: CGFloat = 32

    private(set) var team = Team()
    /// The team menu, made when it opens.
    var teamMenu: (() -> NSMenu?)?
    var onInvite: (() -> Void)?
    private let chip = ClassicCloudPressButton(label: ClassicCloudStrings.activeTeam)
    private let chipIcon = NSImageView(), chipChevron = NSImageView()
    private let chipLabel = NSTextField(labelWithString: "")
    private let invite = ClassicCloudPressButton(label: ClassicCloudStrings.invitePeople)
    private let inviteIcon = NSImageView()
    private let inviteLabel = NSTextField(labelWithString: ClassicCloudStrings.invite)

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        chip.setAccessibilityIdentifier("cmux.classicCloud.team")
        chip.themedToolTip = ClassicCloudStrings.activeTeam
        chip.onPress = { [weak self] in self?.openMenu() }
        invite.setAccessibilityIdentifier("cmux.classicCloud.invite")
        invite.themedToolTip = ClassicCloudStrings.invitePeople
        invite.onPress = { [weak self] in self?.onInvite?() }
        chipLabel.lineBreakMode = .byTruncatingTail
        chipLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        chipIcon.image = .icon(symbol: "person.2", size: 12)
        chipChevron.image = .icon(symbol: "chevron.down", size: 9)
        inviteIcon.image = .icon(symbol: "person.badge.plus", size: 12)
        fill(chip, [chipIcon, chipLabel, chipChevron])
        fill(invite, [inviteIcon, inviteLabel])
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Self.height),
            chip.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Metrics.space2),
            chip.trailingAnchor.constraint(lessThanOrEqualTo: invite.leadingAnchor, constant: -Metrics.space2),
            invite.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Metrics.space2),
        ])
        show(team)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private func fill(_ button: ClassicCloudPressButton, _ views: [NSView]) {
        let row = NSStackView(views: views)
        row.spacing = Metrics.space2
        row.translatesAutoresizingMaskIntoConstraints = false
        button.addSubview(row)
        addSubview(button)
        NSLayoutConstraint.activate([
            button.centerYAnchor.constraint(equalTo: centerYAnchor), button.heightAnchor.constraint(equalToConstant: 22),
            row.leadingAnchor.constraint(equalTo: button.leadingAnchor, constant: Metrics.space3),
            row.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: -Metrics.space3),
            row.centerYAnchor.constraint(equalTo: button.centerYAnchor),
        ])
    }

    func show(_ next: Team) {
        team = next
        let name = next.name ?? ClassicCloudStrings.noTeam
        chipLabel.stringValue = name
        chip.isEnabled = !next.isSwitching
        chip.setAccessibilityLabel("\(ClassicCloudStrings.activeTeam), \(name)")
        chip.setAccessibilityValue(next.isSwitching ? ClassicCloudStrings.switchingTeams : "")
        invite.isHidden = next.name == nil
    }

    private func openMenu() {
        guard let menu = teamMenu?(), !menu.items.isEmpty else { return }
        menu.popUp(positioning: nil, at: CmuxPopoverAnchor.menuPoint(in: chip, gap: PopupPlacement.defaultGap), in: chip)
    }

    func applyColors() {
        performWithTheme {
            for label in [chipLabel, inviteLabel] { (label.font, label.textColor) = (Typography.caption, Palette.textSecondary) }
            for icon in [chipIcon, chipChevron, inviteIcon] { icon.contentTintColor = Palette.textSecondary }
        }
        for button in [chip, invite] { button.paint() }
    }
}
