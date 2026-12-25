import AppKit
import CmuxNextDesign

/// The home page's Settings Phase 1 parity building blocks: 12 pt rounded group cards, 12×16 / 58 pt rows,
/// switch and permission rows, icon wells, signed-out / empty / error cards, and the numbered setup guide.
@MainActor
enum MacScreenHomeParts {
    static let cardCornerRadius: CGFloat = 12
    static let rowInsets = NSEdgeInsets(top: 12, left: 16, bottom: 12, right: 16)
    static let rowMinHeight: CGFloat = 58

    /// A 12 pt rounded Settings card with a subtle hairline border that clips recessed child rows to its corners.
    static func card(content: NSView) -> NSView {
        let card = MacScreenFill(\.card, shape: .rounded(cardCornerRadius), bordered: true, clips: true)
        card.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            content.topAnchor.constraint(equalTo: card.topAnchor),
            content.bottomAnchor.constraint(equalTo: card.bottomAnchor),
        ])
        return card
    }

    /// A titled Settings group card: flush muted header (with optional trailing count meta) over a 12 pt card.
    static func section(_ title: String, meta: String? = nil, content: NSView) -> NSView {
        let heading = MacScreenText(title, font: MacScreenType.emphasized, ink: \.secondary)
        let header: NSView
        if let meta {
            let count = MacScreenText(meta, font: MacScreenType.stats, ink: \.tertiary)
            count.setContentCompressionResistancePriority(.required, for: .horizontal)
            header = MacScreenStack.make(.horizontal, spacing: 8, alignment: .centerY, [heading, MacScreenSpacer(), count],
                                         insets: NSEdgeInsets(top: 0, left: 2, bottom: 0, right: 2))
        } else {
            header = MacScreenStack.make(.horizontal, spacing: 0, alignment: .centerY, [heading, MacScreenSpacer()],
                                         insets: NSEdgeInsets(top: 0, left: 2, bottom: 0, right: 2))
        }
        let column = MacScreenStack.make(.vertical, spacing: 9, alignment: .leading)
        MacScreenStack.addFullWidth(header, to: column)
        MacScreenStack.addFullWidth(card(content: content), to: column)
        return column
    }

    /// Wraps `view` in a Settings row with 12×16 padding, optional minimum height (58 pt) and recessed inset fill.
    static func row(_ view: NSView, insets: NSEdgeInsets = rowInsets, minHeight: CGFloat = rowMinHeight,
                    insetFill: Bool = false) -> NSView {
        let container: NSView
        if insetFill {
            container = MacScreenFill(\.inset)
        } else {
            let box = MacScreenFlippedView()
            box.translatesAutoresizingMaskIntoConstraints = false
            container = box
        }
        view.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(view)
        let hugTop = view.topAnchor.constraint(equalTo: container.topAnchor, constant: insets.top)
        hugTop.priority = .defaultLow
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: insets.left),
            view.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -insets.right),
            view.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            view.topAnchor.constraint(greaterThanOrEqualTo: container.topAnchor, constant: insets.top),
            view.bottomAnchor.constraint(lessThanOrEqualTo: container.bottomAnchor, constant: -insets.bottom),
            hugTop,
        ])
        if minHeight > 0 {
            let height = container.heightAnchor.constraint(greaterThanOrEqualToConstant: minHeight)
            height.priority = .init(999)
            height.isActive = true
        }
        return container
    }

    /// A 28×28 rounded-7 icon badge (neutral info or subtle amber warning).
    static func iconBadge(_ symbol: String, warning: Bool = false) -> NSView {
        let well = warning
            ? MacScreenFill(\.warningFill, shape: .rounded(7), bordered: true, border: \.warningBorder)
            : MacScreenFill(\.iconWell, shape: .rounded(7), bordered: true)
        let glyph = MacScreenGlyph(symbol, font: MacScreenType.body, ink: warning ? \.attention : \.secondary)
        well.addSubview(glyph)
        NSLayoutConstraint.activate([
            well.widthAnchor.constraint(equalToConstant: 28),
            well.heightAnchor.constraint(equalToConstant: 28),
            glyph.centerXAnchor.constraint(equalTo: well.centerXAnchor),
            glyph.centerYAnchor.constraint(equalTo: well.centerYAnchor),
        ])
        well.setContentHuggingPriority(.required, for: .horizontal)
        well.setContentCompressionResistancePriority(.required, for: .horizontal)
        return well
    }

    /// A 30×30 rounded-8 device icon well for Your Devices rows.
    static func deviceIconWell(_ symbol: String, muted: Bool = false) -> NSView {
        let well = MacScreenFill(\.iconWell, shape: .rounded(8), bordered: true)
        let glyph = MacScreenGlyph(symbol, font: MacScreenType.deviceGlyph, ink: muted ? \.tertiary : \.primary)
        well.addSubview(glyph)
        NSLayoutConstraint.activate([
            well.widthAnchor.constraint(equalToConstant: 30),
            well.heightAnchor.constraint(equalToConstant: 30),
            glyph.centerXAnchor.constraint(equalTo: well.centerXAnchor),
            glyph.centerYAnchor.constraint(equalTo: well.centerYAnchor),
        ])
        well.setContentHuggingPriority(.required, for: .horizontal)
        well.setContentCompressionResistancePriority(.required, for: .horizontal)
        return well
    }

    /// The card's padded column (used by classic debug look).
    static func cardColumn() -> NSStackView {
        MacScreenStack.make(.vertical, spacing: 12, alignment: .leading, insets: NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16))
    }

    /// A note in the secondary ink, padded inside a Settings row.
    static func note(_ text: String) -> NSView {
        row(MacScreenText(text, font: MacScreenType.detail, ink: \.secondary, wraps: true),
            insets: NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16))
    }

    /// Empty-state block with title and actionable instruction line.
    static func emptyCard(title: String, detail: String) -> NSView {
        let copy = MacScreenStack.make(.vertical, spacing: 3, alignment: .leading)
        MacScreenStack.addFullWidth(MacScreenText(title, font: MacScreenType.emphasized, ink: \.primary, wraps: true), to: copy)
        MacScreenStack.addFullWidth(MacScreenText(detail, font: MacScreenType.detail, ink: \.secondary, wraps: true), to: copy)
        return row(copy, insets: NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16))
    }

    /// Hub / device-list error block with a subtle warning badge.
    static func errorCard(detail: String) -> NSView {
        let text = MacScreenText(detail, font: MacScreenType.detail, ink: \.secondary, wraps: true)
        text.setContentHuggingPriority(.init(1), for: .horizontal)
        text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let line = MacScreenStack.make(.horizontal, spacing: 12, alignment: .centerY, [iconBadge("icloud.slash", warning: true), text])
        return row(line, insets: NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16))
    }

    /// Signed-out Sign In card: padded title/subtitle + Sign In button row, and a recessed full-width backend footer.
    static func signedOutCard(title: String, detail: String, backend: String?,
                              onSignIn: @escaping @MainActor () -> Void) -> NSView {
        let content = MacScreenStack.make(.vertical, spacing: 0, alignment: .leading)
        let copy = MacScreenStack.make(.vertical, spacing: 2, alignment: .leading)
        MacScreenStack.addFullWidth(MacScreenText(title, font: MacScreenType.emphasized, ink: \.primary, wraps: true), to: copy)
        MacScreenStack.addFullWidth(MacScreenText(detail, font: MacScreenType.detail, ink: \.secondary, wraps: true), to: copy)
        copy.setContentHuggingPriority(.init(1), for: .horizontal)
        copy.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let signIn = SignInButton(onSignIn: onSignIn)
        signIn.setAccessibilityIdentifier("macScreen.home.signIn")
        let top = MacScreenStack.make(.horizontal, spacing: 16, alignment: .centerY, [copy, signIn])
        MacScreenStack.addFullWidth(row(top), to: content)
        if let label = SignInButton.backendLineLabel(backend) {
            MacScreenStack.addFullWidth(MacScreenFill.divider(), to: content)
            let footer = MacScreenStack.make(.horizontal, spacing: 8, alignment: .centerY, [label, MacScreenSpacer()])
            MacScreenStack.addFullWidth(
                row(footer, insets: NSEdgeInsets(top: 11, left: 16, bottom: 11, right: 16), minHeight: 0, insetFill: true),
                to: content
            )
        }
        return content
    }

    /// Numbered "Enable screensharing" guide card (`1.` / `2.` rows) with an optional primary permission action row.
    static func enableGuideCard(title: String, steps: [(text: String, emphasized: [String])]) -> NSView {
        let stepsStack = MacScreenStack.make(.vertical, spacing: 4, alignment: .leading)
        for (index, step) in steps.enumerated() {
            let number = MacScreenText("\(index + 1).", font: MacScreenType.stats, ink: \.tertiary)
            number.setContentHuggingPriority(.required, for: .horizontal)
            number.setContentCompressionResistancePriority(.required, for: .horizontal)
            let copy = MacScreenText(step.text, font: MacScreenType.detail, ink: \.secondary, wraps: true, emphasizedRuns: step.emphasized)
            copy.setContentHuggingPriority(.init(1), for: .horizontal)
            copy.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let line = MacScreenStack.make(.horizontal, spacing: 6, alignment: .firstBaseline, [number, copy])
            MacScreenStack.addFullWidth(line, to: stepsStack)
        }
        let body = MacScreenStack.make(.vertical, spacing: 6, alignment: .leading)
        MacScreenStack.addFullWidth(MacScreenText(title, font: MacScreenType.emphasized, ink: \.primary), to: body)
        MacScreenStack.addFullWidth(stepsStack, to: body)
        body.setContentHuggingPriority(.init(1), for: .horizontal)
        body.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let inner = MacScreenStack.make(.horizontal, spacing: 12, alignment: .top, [iconBadge("info.circle"), body])
        return card(content: row(inner, insets: NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16), minHeight: 0, insetFill: true))
    }

    /// A switch with its title and detail before it: the label leads, the Tahoe switch trails.
    static func switchRow(title: String, detail: String, isOn: Bool, enabled: Bool = true, emphasized: Bool = false,
                          topAligned: Bool = false, id: String, change: @escaping (Bool) -> Void) -> NSView {
        let labels = MacScreenStack.make(.vertical, spacing: 2, alignment: .leading)
        MacScreenStack.addFullWidth(MacScreenText(title, font: MacScreenType.emphasized, wraps: true), to: labels)
        MacScreenStack.addFullWidth(MacScreenText(detail, font: MacScreenType.detail, ink: \.secondary, wraps: true), to: labels)
        let toggle = MacScreenSwitch(id: id, label: title)
        toggle.isOn = isOn
        toggle.isEnabled = enabled
        toggle.onChange = change
        let row = MacScreenStack.make(.horizontal, spacing: 16, alignment: topAligned ? .top : .centerY, [labels, toggle])
        labels.setContentHuggingPriority(.init(1), for: .horizontal)
        labels.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return row
    }

    /// A permission's row: granted, or a high-contrast primary button that opens its System Settings pane.
    static func permissionRow(title: String, detail: String, granted: Bool, action: String? = nil, id: String? = nil,
                              open: @escaping () -> Void) -> NSView {
        let leading: NSView = granted
            ? MacScreenGlyph("checkmark.circle.fill", font: MacScreenType.body, ink: \.success)
            : iconBadge("exclamationmark.triangle", warning: true)
        let labels = MacScreenStack.make(.vertical, spacing: 2, alignment: .leading)
        MacScreenStack.addFullWidth(MacScreenText(title, font: MacScreenType.emphasized, wraps: true), to: labels)
        MacScreenStack.addFullWidth(MacScreenText(detail, font: MacScreenType.detail, ink: \.secondary, wraps: true), to: labels)
        labels.setContentHuggingPriority(.init(1), for: .horizontal)
        labels.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let trailing: NSView = granted
            ? MacScreenText(L.t("macScreen.home.granted", "Allowed"), font: MacScreenType.detail, ink: \.secondary)
            : MacScreenButton(action ?? L.t("macScreen.home.openSettings", "Open System Settings"), role: .primary, action: open)
        let row = MacScreenStack.make(.horizontal, spacing: 12, alignment: .centerY, [leading, labels, trailing])
        if let id { row.setAccessibilityIdentifier(id) }
        return row
    }

    /// Trailing section count meta for Your Devices (`"5 online · 3 offline"`, `"2 online"`, or `"3 offline"`).
    static func devicesMeta(online: Int, offline: Int) -> String? {
        guard online > 0 || offline > 0 else { return nil }
        if online > 0, offline > 0 {
            return String(format: L.t("macScreen.home.metaOnlineOffline", "%d online · %d offline"), online, offline)
        }
        if online > 0 {
            return String(format: L.t("macScreen.home.metaOnline", "%d online"), online)
        }
        return String(format: L.t("macScreen.home.offlineCount", "%d offline"), offline)
    }

    /// One quiet Settings-style device row: 30×30 icon well, title + quiet subtitle, trailing action(s), optional checklist.
    static func deviceRow(glyph: String, name: String, subtitle: String?, subtitleInk: KeyPath<MacScreenColors, NSColor>,
                          subtitleId: String? = nil, offline: Bool, trailing: NSView?, checklist: NSView? = nil,
                          onDoubleClick: (() -> Void)? = nil) -> NSView {
        let title = MacScreenText(name, font: MacScreenType.emphasized, ink: offline ? \.secondary : \.primary)
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        title.setAccessibilityIdentifier("macScreen.home.name.\(name)")
        let copy = MacScreenStack.make(.vertical, spacing: 2, alignment: .leading, [title])
        copy.setContentHuggingPriority(.init(1), for: .horizontal)
        copy.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        if let subtitle {
            let caption = MacScreenText(subtitle, font: MacScreenType.detail, ink: subtitleInk)
            if let subtitleId { caption.setAccessibilityIdentifier(subtitleId) }
            copy.addArrangedSubview(caption)
        }
        var views: [NSView] = [deviceIconWell(glyph, muted: offline), copy]
        if let trailing { views.append(trailing) }
        // Start cmux on NAME says the name again: a long one is cut there first, so the row's own name stays readable.
        if offline, let trailing { trailing.widthAnchor.constraint(lessThanOrEqualToConstant: 240).isActive = true }
        let insets = offline ? NSEdgeInsets(top: 11, left: 16, bottom: 11, right: 16) : rowInsets
        let line = MacScreenStack.make(.horizontal, spacing: 12, alignment: .centerY, views)
        let body = MacScreenStack.make(.vertical, spacing: 0, alignment: .leading)
        MacScreenStack.addFullWidth(row(line, insets: insets, minHeight: offline ? 52 : rowMinHeight, insetFill: offline), to: body)
        if let checklist {
            let inset = MacScreenStack.make(.vertical, spacing: 0, alignment: .leading, [checklist],
                                            insets: NSEdgeInsets(top: 0, left: 58, bottom: 12, right: 16))
            checklist.widthAnchor.constraint(equalTo: inset.widthAnchor, constant: -74).isActive = true
            MacScreenStack.addFullWidth(inset, to: body)
        }
        let container = MacScreenRowView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.onDoubleClick = onDoubleClick
        container.addSubview(body)
        NSLayoutConstraint.activate([
            body.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            body.topAnchor.constraint(equalTo: container.topAnchor),
            body.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        return container
    }

    /// Quiet disclosure toggle for offline Macs: clean chevron + `Offline (N)` (no redundant "Show" label), clickable across the row.
    static func offlineDisclosureRow(count: Int, expanded: Bool, toggle: @escaping () -> Void) -> NSView {
        let chevron = MacScreenButton("", role: .icon, symbol: expanded ? "chevron.down" : "chevron.right",
                                      id: "macScreen.home.offlineChevron", action: toggle)
        chevron.setAccessibilityElement(false)
        let label = MacScreenButton(String(format: L.t("macScreen.home.offlineGroup", "Offline (%d)"), count), role: .icon,
                                    id: "macScreen.home.offlineGroup", action: toggle)
        label.setAccessibilityValue(expanded ? "expanded" : "collapsed")
        let stack = MacScreenStack.make(.horizontal, spacing: 6, alignment: .centerY, [chevron, label, MacScreenSpacer()],
                                        insets: NSEdgeInsets(top: 12, left: 16, bottom: 12, right: 16))
        let container = MacScreenRowView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.onClick = toggle
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        return container
    }
}
