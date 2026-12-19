public import AppKit
import CmuxNextDesign

/// Native AppKit modal card for explicitly sharing a remote workspace (`POST /v1/collab/workspaces/{id}/shares`)
/// and revoking existing teammate shares (`DELETE .../shares/{user_id}`).
///
/// Only remote workspaces appear here; local workspaces are excluded by `CollabPrivacyGuard`.
final class CollabShareSheetView: NSView {
    var onDismiss: (() -> Void)?
    var onGrantShare: ((_ workspaceID: String, _ userID: String, _ role: CollabWorkspaceRole) -> Void)?
    var onRevokeShare: ((_ workspaceID: String, _ userID: String) -> Void)?

    private let scrim = NSView()
    private let card = NSView()
    private let titleLabel = NSTextField(labelWithString: CollabStrings.shareSheetTitle)
    private let subtitleLabel = NSTextField(wrappingLabelWithString: CollabStrings.shareSheetSubtitle)
    private let workspacePopup = NSPopUpButton()
    private let userField = NSTextField()
    private let roleControl = NSSegmentedControl(labels: [CollabStrings.roleEditor, CollabStrings.roleViewer], trackingMode: .selectOne, target: nil, action: nil)
    private let sharesHeader = NSTextField(labelWithString: CollabStrings.shareSheetActiveMembers)
    private let sharesStack = NSStackView()
    private let cancelButton = CollabChromeButton(title: CollabStrings.cancel)
    private let grantButton = CollabChromeButton(title: CollabStrings.shareSheetGrant)

    private var workspaceIDs: [String] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        buildLayout()
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func buildLayout() {
        scrim.wantsLayer = true
        scrim.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scrim)

        card.wantsLayer = true
        card.layer?.cornerRadius = Metrics.surfaceCornerRadius
        card.layer?.cornerCurve = .continuous
        card.layer?.borderWidth = Metrics.lineWidth(1)
        card.translatesAutoresizingMaskIntoConstraints = false
        addSubview(card)

        titleLabel.font = Typography.bodyEmphasized
        subtitleLabel.font = Typography.caption
        subtitleLabel.maximumNumberOfLines = 3
        subtitleLabel.preferredMaxLayoutWidth = 380

        userField.font = Typography.body
        userField.placeholderString = CollabStrings.shareSheetUserPlaceholder
        userField.bezelStyle = .roundedBezel

        roleControl.selectedSegment = 0
        sharesHeader.font = Typography.header

        sharesStack.orientation = .vertical
        sharesStack.alignment = .leading
        sharesStack.spacing = Metrics.space1

        cancelButton.onPress = { [weak self] in self?.onDismiss?() }
        grantButton.isProminent = true
        grantButton.onPress = { [weak self] in self?.submitGrant() }

        let buttonSpacer = NSView()
        buttonSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttonRow = NSStackView(views: [buttonSpacer, cancelButton, grantButton])
        buttonRow.orientation = .horizontal
        buttonRow.spacing = Metrics.space2
        NSLayoutConstraint.activate([
            cancelButton.heightAnchor.constraint(equalToConstant: 28),
            grantButton.heightAnchor.constraint(equalToConstant: 28),
        ])

        let form = NSStackView(views: [
            titleLabel,
            subtitleLabel,
            workspacePopup,
            userField,
            roleControl,
            CollabHairlineView(vertical: false),
            sharesHeader,
            sharesStack,
            buttonRow,
        ])
        form.orientation = .vertical
        form.alignment = .leading
        form.spacing = Metrics.space2
        form.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(form)

        for full in [workspacePopup, userField, sharesStack, buttonRow] as [NSView] {
            full.widthAnchor.constraint(equalTo: form.widthAnchor).isActive = true
        }

        NSLayoutConstraint.activate([
            scrim.topAnchor.constraint(equalTo: topAnchor),
            scrim.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrim.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrim.bottomAnchor.constraint(equalTo: bottomAnchor),

            card.centerXAnchor.constraint(equalTo: centerXAnchor),
            card.centerYAnchor.constraint(equalTo: centerYAnchor),
            card.widthAnchor.constraint(equalToConstant: 420),

            form.topAnchor.constraint(equalTo: card.topAnchor, constant: Metrics.space4),
            form.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: Metrics.space4),
            form.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -Metrics.space4),
            form.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -Metrics.space4),
        ])
    }

    /// Populates the sheet with ONLY shareable remote workspaces and active shares for the current workspace.
    func configure(state: CollabState) {
        workspacePopup.removeAllItems()
        workspaceIDs = []

        var seen = Set<String>()
        for ws in state.sharedWorkspaces where ws.role.canManageShares && !ws.isRevoked {
            workspacePopup.addItem(withTitle: "\(ws.displayName) (\(ws.remoteWorkspaceID))")
            workspaceIDs.append(ws.id)
            seen.insert(ws.id)
        }
        for remote in state.privateRemoteWorkspaces where !seen.contains(remote.id) {
            let host = remote.remoteHostLabel ?? remote.machineID
            workspacePopup.addItem(withTitle: "\(remote.title) · \(host)")
            workspaceIDs.append(remote.id)
            seen.insert(remote.id)
        }
        if let selected = state.selectedWorkspaceID, let idx = workspaceIDs.firstIndex(of: selected) {
            workspacePopup.selectItem(at: idx)
        }
        grantButton.isEnabled = !workspaceIDs.isEmpty

        for view in sharesStack.arrangedSubviews {
            sharesStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        let activeShares = (state.selectedWorkspace?.shares ?? []).filter(\.isActive)
        if activeShares.isEmpty {
            let empty = NSTextField(labelWithString: CollabStrings.shareSheetNoMembers)
            empty.font = Typography.caption
            empty.identifier = NSUserInterfaceItemIdentifier("collab.share.muted")
            sharesStack.addArrangedSubview(empty)
        } else {
            for share in activeShares {
                let row = makeShareRow(share: share)
                sharesStack.addArrangedSubview(row)
                row.widthAnchor.constraint(equalTo: sharesStack.widthAnchor).isActive = true
            }
        }
        userField.stringValue = ""
        applyTheme()
    }

    private func makeShareRow(share: CollabWorkspaceShare) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = Metrics.space2
        let label = NSTextField(labelWithString: "\(share.userID) · \(CollabStrings.roleLabel(share.role))")
        label.font = Typography.body
        label.identifier = NSUserInterfaceItemIdentifier("collab.share.row")
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let revoke = CollabChromeButton(title: CollabStrings.revoke)
        revoke.onPress = { [weak self] in self?.onRevokeShare?(share.workspaceID, share.userID) }
        revoke.heightAnchor.constraint(equalToConstant: 24).isActive = true
        row.addArrangedSubview(label)
        row.addArrangedSubview(spacer)
        row.addArrangedSubview(revoke)
        return row
    }

    private func submitGrant() {
        let index = workspacePopup.indexOfSelectedItem
        guard index >= 0, index < workspaceIDs.count else { return }
        let userID = userField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !userID.isEmpty else { return }
        let role: CollabWorkspaceRole = roleControl.selectedSegment == 0 ? .editor : .viewer
        onGrantShare?(workspaceIDs[index], userID, role)
    }

    func applyTheme() {
        performWithTheme {
            scrim.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.28).cgColor
            card.layer?.backgroundColor = Palette.popupSurface.cgColor
            card.layer?.borderColor = Palette.separator.cgColor
            titleLabel.textColor = Palette.textPrimary
            subtitleLabel.textColor = Palette.textSecondary
            sharesHeader.textColor = Palette.textSecondary
            cancelButton.applyTheme()
            grantButton.applyTheme()
            for view in sharesStack.arrangedSubviews {
                if let field = view as? NSTextField {
                    field.textColor = Palette.textTertiary
                } else if let stack = view as? NSStackView {
                    for sub in stack.arrangedSubviews {
                        if let label = sub as? NSTextField { label.textColor = Palette.textPrimary }
                        if let button = sub as? CollabChromeButton { button.applyTheme() }
                    }
                }
            }
        }
    }
}

/// Compact native AppKit modal card for creating a channel (`POST /v1/collab/workspaces/{id}/channels`).
final class CollabNewChannelSheetView: NSView, NSTextFieldDelegate {
    var onDismiss: (() -> Void)?
    var onCreate: ((String) -> Void)?

    private let scrim = NSView()
    private let card = NSView()
    private let titleLabel = NSTextField(labelWithString: CollabStrings.newChannelTitle)
    private let nameField = NSTextField()
    private let cancelButton = CollabChromeButton(title: CollabStrings.cancel)
    private let createButton = CollabChromeButton(title: CollabStrings.create)

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        buildLayout()
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func buildLayout() {
        scrim.wantsLayer = true
        scrim.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scrim)

        card.wantsLayer = true
        card.layer?.cornerRadius = Metrics.surfaceCornerRadius
        card.layer?.cornerCurve = .continuous
        card.layer?.borderWidth = Metrics.lineWidth(1)
        card.translatesAutoresizingMaskIntoConstraints = false
        addSubview(card)

        titleLabel.font = Typography.bodyEmphasized
        nameField.font = Typography.body
        nameField.placeholderString = CollabStrings.newChannelPlaceholder
        nameField.bezelStyle = .roundedBezel
        nameField.delegate = self

        cancelButton.onPress = { [weak self] in self?.onDismiss?() }
        createButton.isProminent = true
        createButton.onPress = { [weak self] in self?.submit() }

        let buttonSpacer = NSView()
        buttonSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttons = NSStackView(views: [buttonSpacer, cancelButton, createButton])
        buttons.orientation = .horizontal
        buttons.spacing = Metrics.space2
        NSLayoutConstraint.activate([
            cancelButton.heightAnchor.constraint(equalToConstant: 28),
            createButton.heightAnchor.constraint(equalToConstant: 28),
        ])

        let form = NSStackView(views: [titleLabel, nameField, buttons])
        form.orientation = .vertical
        form.alignment = .leading
        form.spacing = Metrics.space3
        form.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(form)
        nameField.widthAnchor.constraint(equalTo: form.widthAnchor).isActive = true
        buttons.widthAnchor.constraint(equalTo: form.widthAnchor).isActive = true

        NSLayoutConstraint.activate([
            scrim.topAnchor.constraint(equalTo: topAnchor),
            scrim.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrim.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrim.bottomAnchor.constraint(equalTo: bottomAnchor),

            card.centerXAnchor.constraint(equalTo: centerXAnchor),
            card.centerYAnchor.constraint(equalTo: centerYAnchor),
            card.widthAnchor.constraint(equalToConstant: 340),

            form.topAnchor.constraint(equalTo: card.topAnchor, constant: Metrics.space4),
            form.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: Metrics.space4),
            form.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -Metrics.space4),
            form.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -Metrics.space4),
        ])
    }

    func reset() {
        nameField.stringValue = ""
        applyTheme()
        window?.makeFirstResponder(nameField)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            submit()
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            onDismiss?()
            return true
        }
        return false
    }

    private func submit() {
        let trimmed = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        onCreate?(trimmed)
    }

    func applyTheme() {
        performWithTheme {
            scrim.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.28).cgColor
            card.layer?.backgroundColor = Palette.popupSurface.cgColor
            card.layer?.borderColor = Palette.separator.cgColor
            titleLabel.textColor = Palette.textPrimary
            cancelButton.applyTheme()
            createButton.applyTheme()
        }
    }
}
