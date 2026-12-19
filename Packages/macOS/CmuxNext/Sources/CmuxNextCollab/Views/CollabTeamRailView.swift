public import AppKit
import CmuxNextDesign

/// Leading Slack-style team switcher rail (`54 pt` wide).
///
/// Top tile switches back to the user's personal local & private remote cmux workspaces; below the
/// divider sit team tiles with constant-weight monograms, leading selection indicators, and unread dots.
final class CollabTeamRailView: NSView {
    /// Invoked when the user returns to personal local/remote workspaces.
    var onSelectPersonal: (() -> Void)?
    /// Invoked when the user switches to a team by id.
    var onSelectTeam: ((String) -> Void)?

    private let personalTile: TeamTileView
    private let divider = CollabHairlineView(vertical: false)
    private let teamStack = NSStackView()
    private let statusDot = NSView()
    private var teamTiles: [TeamTileView] = []
    private var connectionState: CollabConnectionState = .idle

    override init(frame: NSRect) {
        personalTile = TeamTileView(monogram: "", symbolName: "laptopcomputer", accessibilityLabel: CollabStrings.personalWorkspacesTooltip)
        super.init(frame: frame)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false

        personalTile.onPress = { [weak self] in self?.onSelectPersonal?() }
        personalTile.toolTip = CollabStrings.personalWorkspacesTooltip
        addSubview(personalTile)
        addSubview(divider)

        teamStack.orientation = .vertical
        teamStack.alignment = .centerX
        teamStack.spacing = Metrics.space2
        teamStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(teamStack)

        statusDot.wantsLayer = true
        statusDot.translatesAutoresizingMaskIntoConstraints = false
        statusDot.layer?.cornerRadius = 4
        addSubview(statusDot)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 54),

            personalTile.topAnchor.constraint(equalTo: topAnchor, constant: Metrics.space3),
            personalTile.centerXAnchor.constraint(equalTo: centerXAnchor),
            personalTile.widthAnchor.constraint(equalToConstant: 40),
            personalTile.heightAnchor.constraint(equalToConstant: 40),

            divider.topAnchor.constraint(equalTo: personalTile.bottomAnchor, constant: Metrics.space2),
            divider.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Metrics.space3),
            divider.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Metrics.space3),

            teamStack.topAnchor.constraint(equalTo: divider.bottomAnchor, constant: Metrics.space2),
            teamStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            teamStack.trailingAnchor.constraint(equalTo: trailingAnchor),

            statusDot.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Metrics.space3),
            statusDot.centerXAnchor.constraint(equalTo: centerXAnchor),
            statusDot.widthAnchor.constraint(equalToConstant: 8),
            statusDot.heightAnchor.constraint(equalToConstant: 8),
        ])
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyTheme()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
    }

    /// Updates rendered teams, active selection, and live connection dot.
    func update(teams: [CollabTeam], selectedTeamID: String?, connectionState: CollabConnectionState) {
        self.connectionState = connectionState
        for tile in teamTiles {
            teamStack.removeArrangedSubview(tile)
            tile.removeFromSuperview()
        }
        teamTiles.removeAll()

        for team in teams {
            let tile = TeamTileView(monogram: team.monogram, symbolName: nil, accessibilityLabel: team.name)
            tile.toolTip = team.name
            tile.isSelected = team.id == selectedTeamID
            tile.hasUnread = team.unreadCount > 0
            tile.onPress = { [weak self] in self?.onSelectTeam?(team.id) }
            NSLayoutConstraint.activate([
                tile.widthAnchor.constraint(equalToConstant: 40),
                tile.heightAnchor.constraint(equalToConstant: 40),
            ])
            teamStack.addArrangedSubview(tile)
            teamTiles.append(tile)
        }
        applyTheme()
    }

    func applyTheme() {
        performWithTheme {
            layer?.backgroundColor = Palette.stripBackground.cgColor
            divider.applyTheme()
            personalTile.applyTheme()
            for tile in teamTiles { tile.applyTheme() }
            switch connectionState {
            case .connected:
                statusDot.layer?.backgroundColor = Palette.success.cgColor
                statusDot.toolTip = CollabStrings.statusConnected
            case .connecting, .reconnecting:
                statusDot.layer?.backgroundColor = Palette.attention.cgColor
                statusDot.toolTip = CollabStrings.statusReconnecting
            case .revoked:
                statusDot.layer?.backgroundColor = Palette.danger.cgColor
                statusDot.toolTip = CollabStrings.statusRevoked
            case .disabled, .idle:
                statusDot.layer?.backgroundColor = Palette.textTertiary.cgColor
                statusDot.toolTip = CollabStrings.statusOffline
            }
        }
    }

    /// Single `40×40` team switcher tile with constant weight and fill-only press state.
    private final class TeamTileView: NSView {
        private var chromeHover: ChromeHover?
        private let label = NSTextField(labelWithString: "")
        private let iconView = NSImageView()
        private let activeBar = NSView()
        private let unreadDot = NSView()
        private let symbolName: String?

        var onPress: (() -> Void)?
        var isSelected = false {
            didSet {
                chromeHover?.state.selected = isSelected
                activeBar.isHidden = !isSelected
                applyTheme()
            }
        }
        var hasUnread = false {
            didSet { unreadDot.isHidden = !hasUnread }
        }

        init(monogram: String, symbolName: String?, accessibilityLabel: String) {
            self.symbolName = symbolName
            super.init(frame: .zero)
            wantsLayer = true
            translatesAutoresizingMaskIntoConstraints = false

            let hover = ChromeHover(self, cornerRadius: Metrics.insetCornerRadius)
            hover.followPointer()
            chromeHover = hover

            activeBar.wantsLayer = true
            activeBar.layer?.cornerRadius = 1.5
            activeBar.translatesAutoresizingMaskIntoConstraints = false
            activeBar.isHidden = true
            addSubview(activeBar)

            unreadDot.wantsLayer = true
            unreadDot.layer?.cornerRadius = 3.5
            unreadDot.translatesAutoresizingMaskIntoConstraints = false
            unreadDot.isHidden = true
            addSubview(unreadDot)

            if let symbolName {
                let config = NSImage.SymbolConfiguration(pointSize: Metrics.iconSize, weight: .regular)
                let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: accessibilityLabel)?
                    .withSymbolConfiguration(config)
                image?.isTemplate = true
                iconView.image = image
                iconView.translatesAutoresizingMaskIntoConstraints = false
                addSubview(iconView)
                NSLayoutConstraint.activate([
                    iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
                    iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
                ])
            } else {
                label.stringValue = monogram
                label.font = Typography.bodyEmphasized
                label.alignment = .center
                label.translatesAutoresizingMaskIntoConstraints = false
                addSubview(label)
                NSLayoutConstraint.activate([
                    label.centerXAnchor.constraint(equalTo: centerXAnchor),
                    label.centerYAnchor.constraint(equalTo: centerYAnchor),
                ])
            }

            NSLayoutConstraint.activate([
                activeBar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: -5),
                activeBar.centerYAnchor.constraint(equalTo: centerYAnchor),
                activeBar.widthAnchor.constraint(equalToConstant: 3),
                activeBar.heightAnchor.constraint(equalToConstant: 18),

                unreadDot.topAnchor.constraint(equalTo: topAnchor, constant: 4),
                unreadDot.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
                unreadDot.widthAnchor.constraint(equalToConstant: 7),
                unreadDot.heightAnchor.constraint(equalToConstant: 7),
            ])

            setAccessibilityElement(true)
            setAccessibilityRole(.button)
            setAccessibilityLabel(accessibilityLabel)
            applyTheme()
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override func layout() {
            super.layout()
            chromeHover?.layout()
        }

        override func mouseDown(with event: NSEvent) {
            chromeHover?.state.pressed = true
        }

        override func mouseDragged(with event: NSEvent) {
            let local = convert(event.locationInWindow, from: nil)
            chromeHover?.state.pressed = bounds.contains(local)
        }

        override func mouseUp(with event: NSEvent) {
            let local = convert(event.locationInWindow, from: nil)
            chromeHover?.state.pressed = false
            if bounds.contains(local) { onPress?() }
        }

        func applyTheme() {
            performWithTheme {
                chromeHover?.refresh(animated: false)
                activeBar.layer?.backgroundColor = Palette.textPrimary.cgColor
                unreadDot.layer?.backgroundColor = Palette.statusUnread.cgColor
                let fg = isSelected ? Palette.textPrimary : Palette.textSecondary
                label.textColor = fg
                iconView.contentTintColor = fg
            }
        }
    }
}
