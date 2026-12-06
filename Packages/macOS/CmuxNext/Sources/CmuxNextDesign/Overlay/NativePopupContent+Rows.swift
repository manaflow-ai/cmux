import AppKit
import CmuxNextIcons

/// Builds one row's view: its control, accessories and actions (split from NativePopupContent.swift).
extension NativePopupContent {
    func makeRow(_ row: NativePopupRow, hasIconColumn: Bool) -> NSView {
        listWork.configured()
        if row.kind == .separator { return NSBox.separator() }
        if row.kind == .textField {
            let field = NSTextField(string: row.value ?? "")
            field.focusRingType = .none
            field.placeholderString = row.placeholder ?? row.label
            field.font = Typography.body
            field.isEnabled = row.disabled != true
            field.delegate = self
            field.setAccessibilityLabel(row.label)
            fields[row.id] = field
            return field
        }
        if row.kind == .slider, let descriptor = row.slider {
            let view = NativePopupSliderView(row: row, descriptor: descriptor)
            let owns = { [weak self, weak view] in self?.owns(view) == true }
            view.change = { [weak self] value in if owns() { self?.emit(.change, row.id, value) } }
            view.prepareCommit = { [weak self] in
                guard let self, owns() else { return nil }
                let identity = presentationIdentity
                return { [weak self] in
                    guard let self, isPresentationActive, presentationIdentity == identity else { return }
                    commit()
                }
            }
            view.escape = { [weak self] in if owns() { self?.dismiss() } }
            view.slider.interactionEnded = { [weak self] in self?.applyPendingInteraction() }
            view.slider.navigate = { [weak self] key in owns() ? (self?.navigateFromSlider(row.id, key: key) ?? false) : false }
            editableControls[row.id] = view.slider
            return view
        }
        // One right-hand column: controls, the side item, accessory actions, then the key.
        var trailing: [NSView] = []
        if row.kind == .toggle {
            let control = NSSwitch()
            control.state = row.checked == true ? .on : .off
            control.isEnabled = row.disabled != true
            control.setAccessibilityLabel(row.label)
            bind(control) { [weak self] sender in
                guard let control = sender as? NSSwitch else { return }
                self?.emit(.change, row.id, control.state == .on ? "true" : "false")
            }
            editableControls[row.id] = control
            trailing.append(control)
        } else if row.kind == .choice {
            let control = NSSegmentedControl(labels: (row.options ?? []).map(\.label), trackingMode: .selectOne, target: nil, action: nil)
            for (index, option) in (row.options ?? []).enumerated() {
                control.setEnabled(option.disabled != true, forSegment: index)
                if option.id == row.value { control.selectedSegment = index }
            }
            control.isEnabled = row.disabled != true
            control.setAccessibilityLabel(row.label)
            bind(control) { [weak self] sender in
                guard let control = sender as? NSSegmentedControl,
                      let options = row.options, options.indices.contains(control.selectedSegment) else { return }
                self?.emit(.change, row.id, options[control.selectedSegment].id)
            }
            editableControls[row.id] = control
            trailing.append(control)
        } else if row.kind == .slider {
            let slider = NativePopupTrackingSlider(value: Double(row.value ?? "") ?? row.minimum ?? 0,
                                  minValue: row.minimum ?? 0, maxValue: row.maximum ?? 1,
                                  target: nil, action: nil)
            slider.isContinuous = true
            slider.interactionEnded = { [weak self] in self?.applyPendingInteraction() }
            slider.isEnabled = row.disabled != true
            slider.setAccessibilityLabel(row.label)
            let preferredWidth = slider.widthAnchor.constraint(equalToConstant: 120)
            preferredWidth.priority = .defaultHigh
            preferredWidth.isActive = true
            slider.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            bind(slider) { [weak self] sender in
                guard let slider = sender as? NSSlider else { return }
                let step = row.step ?? 0
                let value = step > 0 ? ((slider.doubleValue - slider.minValue) / step).rounded() * step + slider.minValue : slider.doubleValue
                self?.emit(.change, row.id, String(min(slider.maxValue, max(slider.minValue, value))))
            }
            editableControls[row.id] = slider
            trailing.append(slider)
        }
        if row.kind == .action, row.opensChildren {
            trailing.append(sideItem(for: row))
        }
        for action in row.actions ?? [] {
            let button = NSButton(title: action.label, target: nil, action: nil)
            button.isBordered = false
            button.font = Typography.caption
            button.isEnabled = row.disabled != true && action.disabled != true
            if let icon = action.icon { button.image = NSImage.icon(IconName(icon), size: 14) }
            bind(button) { [weak self] _ in self?.emit(.pick, action.id, nil) }
            editableControls[action.id] = button
            trailing.append(button)
        }
        if row.isLoading {
            // `experiments.menuRowStates`: the one spinner of the popup's loading row takes the
            // key's slot, at the key's height, so the row and the popup keep their size.
            trailing.append(Self.loadingSpinner())
        } else {
            if let shortcut = row.shortcut {
                let key = PopupRowView.shortcut(shortcut)
                // `experiments.menuStyleV2`: the key column in the secondary label ink.
                if DesignSettings.shared.experiment("menuStyleV2") { (key as? ThemedLabel)?.ink = .secondary }
                trailing.append(key)
            }
            if row.kind == .submenu {
                trailing.append(PopupRowView.shortcut([row.sideLabel, "›"].compactMap(\.self).joined(separator: " ")))
            }
        }
        let accessory = trailing.isEmpty ? nil : NSStackView(views: trailing)
        accessory?.orientation = .horizontal
        accessory?.spacing = 6
        var layout = PopupRowView.Layout()
        layout.hoverFills = false
        layout.minHeight = row.caption != nil ? 44 : (MenuStyle.active.spec.rowHeight ?? PopupStyle.standard.rowHeight)
        let mark = PopupRowView.checkMark(row.checked == true && row.kind != .toggle)
        let leading: NSView
        if hasIconColumn, MenuStyle.active.spec.showsIcons {
            let icon = NSImageView()
            if let name = row.icon { icon.image = NSImage.icon(IconName(name), size: 16) }
            let columns = NSStackView(views: [mark, icon])
            columns.orientation = .horizontal
            columns.spacing = 6
            columns.detachesHiddenViews = false
            mark.widthAnchor.constraint(equalToConstant: layout.leadingColumn).isActive = true
            icon.widthAnchor.constraint(equalToConstant: 16).isActive = true
            layout.leadingColumn += columns.spacing + 16
            leading = columns
        } else { leading = mark }
        let view = PopupRowView(leading: leading, title: row.label, subtitle: row.caption,
                                trailing: accessory, layout: layout, interactive: !row.isNoninteractive)
        // `experiments.menuRowStates`: a disabled row's reason is its amber caption.
        if row.showsReasonCaption { view.subtitleLabel.themeColor = { Palette.attention } }
        if row.kind == .slider, let accessory {
            // Preferred slider width yields to the actual padded row, including narrow rails.
            accessory.leadingAnchor.constraint(greaterThanOrEqualTo: view.contentGuide.leadingAnchor).isActive = true
        }
        view.isEnabled = row.disabled != true
        view.themedToolTip = row.disabledReason
        // Menu selection owns Return/Space. Embedded controls remain focusable, but a row
        // wrapper must not retain the keys after arrows move the menu highlight elsewhere.
        view.takesFocus = false
        view.setAccessibilityIdentifier(row.id)
        view.onHover = { [weak self, weak view] in
            guard let self, let view, owns(view), view.isEnabled else { return }
            selected = row.id
            selectionReason = "pointer"
            paintSelection()
            emit(.highlight, row.id, nil)
        }
        view.onActivate = { [weak self, weak view] in
            guard let self, let view else { return }
            activate(row, view: view)
        }
        return view
    }

    /// A loading row's spinner (`experiments.menuRowStates`): the chrome's loading glyph on the shared
    /// clock, small, so only a loading row costs a view; a rebuild without `loading` drops it.
    fileprivate static func loadingSpinner() -> NSView {
        let spinner = StatusIndicatorView.spinner()
        spinner.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([spinner.widthAnchor.constraint(equalToConstant: 12),
                                     spinner.heightAnchor.constraint(equalToConstant: 12)])
        spinner.spin(true)
        return spinner
    }
}
