#if DEBUG
public import AppKit

/// DEBUG ONLY: the UI shell's Actions scene (Prototypes/UiLayerHost `cmux-ui-actions --shoot DIR --scene
/// action-menus`, goal auto-ui-preview-under-60s). It draws the menus this module builds from the full catalog
/// (``ActionRegistry/standard()``): the menu bar menu (``MenuBarMenuBuilder`` over a signed-in account with running
/// and unread chats, its profile card included), a tab's context menu (``ActionRegistry/makeContextMenu(for:target:entries:implied:arguments:customize:machineID:)``)
/// and the File main menu (``ActionRegistry/makeMainMenuItems(for:)``), each in a window of its own. A menu cannot
/// be shot while closed, so ``MenuSheetView`` lays out the built `NSMenuItem`s as a menu draws them (title, symbol,
/// shortcut, submenu chevron, separators, section headers, a row's own view). A push to CmuxNextActions (a
/// catalog row, a title, a shortcut, a menu's order) gets a before and after without the app.
@MainActor
public struct ActionsUiScene {
    public init() {}

    /// Opens the scene's windows (each a new window: the shooter draws every window a scene opens) and returns what
    /// the caller keeps alive for the shot.
    public static func show() -> [AnyObject] {
        let registry = ActionRegistry.standard()
        var held: [AnyObject] = [registry]

        let menuBar = NSMenu()
        let state = MenuBarMenuState(
            account: .init(lines: ["Ada Lovelace", "ada@example.com"], team: "Manaflow"),
            agentsWorking: 3, agentsNeedingInput: 1, updateReady: true,
            unread: .init([.init(id: "chat-1", title: "Fix the sidebar badge", harness: "claude-code")]),
            running: .init([.init(id: "chat-2", title: "Ship the palette ranking", harness: "codex"),
                            .init(id: "chat-3", title: "Profile the daemon launch", harness: "claude-code")]))
        MenuBarMenuBuilder(registry: registry).fill(menuBar, state: state)
        held.append(open(menuBar, title: "Menu bar"))

        let tab = registry.makeContextMenu(for: .tab, target: ActionTargetRef(kind: .tab, id: "tab-1"))
        held.append(open(tab, title: "Tab context menu"))

        let file = NSMenu()
        registry.makeMainMenuItems(for: .file).forEach(file.addItem)
        held.append(open(file, title: "File menu"))
        return held
    }

    private static func open(_ menu: NSMenu, title: String) -> NSWindow {
        let sheet = MenuSheetView(menu: menu)
        let size = sheet.fittingSize
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.title = "Actions: \(title)"
        window.isReleasedWhenClosed = false
        window.contentView = sheet
        window.setContentSize(size)
        window.orderFrontRegardless()
        sheet.layoutSubtreeIfNeeded()
        return window
    }
}

/// A built menu's rows laid out as an open menu draws them, for a picture of a menu nobody opened: each item's
/// symbol, title, shortcut (modifier glyphs then the key) and submenu chevron; a disabled row in the tertiary label
/// color; separators; section headers; an item's own `view` (the profile card, an extension row) in place.
@MainActor
final class MenuSheetView: NSView {
    private static let width: CGFloat = 320
    private static let rowHeight: CGFloat = 22

    init(menu: NSMenu) {
        super.init(frame: .zero)
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.edgeInsets = NSEdgeInsets(top: 5, left: 0, bottom: 5, right: 0)
        stack.translatesAutoresizingMaskIntoConstraints = false
        for item in menu.items where !item.isHidden {
            let row = Self.row(for: item)
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalToConstant: Self.width).isActive = true
        }
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private static func row(for item: NSMenuItem) -> NSView {
        if item.isSeparatorItem {
            let box = NSBox()
            box.boxType = .separator
            let holder = NSView()
            box.translatesAutoresizingMaskIntoConstraints = false
            holder.addSubview(box)
            NSLayoutConstraint.activate([
                holder.heightAnchor.constraint(equalToConstant: 11),
                box.leadingAnchor.constraint(equalTo: holder.leadingAnchor, constant: 10),
                box.trailingAnchor.constraint(equalTo: holder.trailingAnchor, constant: -10),
                box.centerYAnchor.constraint(equalTo: holder.centerYAnchor),
            ])
            return holder
        }
        if let view = item.view {
            let holder = NSView()
            view.removeFromSuperview()
            view.frame.origin = .zero
            holder.addSubview(view)
            holder.heightAnchor.constraint(equalToConstant: max(view.frame.height, rowHeight)).isActive = true
            view.frame.size.width = width
            return holder
        }
        if item.isSectionHeader {
            let label = NSTextField(labelWithString: item.title)
            label.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
            label.textColor = .secondaryLabelColor
            return padded(label, height: rowHeight)
        }
        let enabled = item.isEnabled
        let row = NSStackView()
        row.orientation = .horizontal
        row.spacing = 6
        let icon = NSImageView()
        icon.image = item.image
        icon.contentTintColor = enabled ? .labelColor : .tertiaryLabelColor
        icon.widthAnchor.constraint(equalToConstant: 16).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 16).isActive = true
        row.addArrangedSubview(icon)
        let title = item.attributedTitle.map { NSTextField(labelWithAttributedString: $0) }
            ?? NSTextField(labelWithString: item.title)
        title.font = .menuFont(ofSize: 0)
        title.textColor = enabled ? .labelColor : .tertiaryLabelColor
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let subtitle = Self.subtitle(item)
        if let subtitle {
            // A row with a second line (a chat's agent, state and place), as the menu draws `subtitle`.
            let second = NSTextField(labelWithString: subtitle)
            second.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            second.textColor = .secondaryLabelColor
            second.lineBreakMode = .byTruncatingTail
            second.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let lines = NSStackView(views: [title, second])
            lines.orientation = .vertical
            lines.alignment = .leading
            lines.spacing = 1
            row.addArrangedSubview(lines)
        } else {
            row.addArrangedSubview(title)
        }
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        row.addArrangedSubview(spacer)
        let trailing = item.hasSubmenu ? "\u{203A}" : shortcut(item)
        if !trailing.isEmpty {
            let key = NSTextField(labelWithString: trailing)
            key.font = .menuFont(ofSize: 0)
            key.textColor = .tertiaryLabelColor
            row.addArrangedSubview(key)
        }
        return padded(row, height: subtitle == nil ? rowHeight : rowHeight + 16)
    }

    /// The row's second line, nil without one (or before macOS 14.4, which has no menu subtitles).
    private static func subtitle(_ item: NSMenuItem) -> String? {
        guard #available(macOS 14.4, *), let text = item.subtitle, !text.isEmpty else { return nil }
        return text
    }

    private static func padded(_ view: NSView, height: CGFloat) -> NSView {
        let holder = NSView()
        view.translatesAutoresizingMaskIntoConstraints = false
        holder.addSubview(view)
        NSLayoutConstraint.activate([
            holder.heightAnchor.constraint(equalToConstant: height),
            view.leadingAnchor.constraint(equalTo: holder.leadingAnchor, constant: 14),
            view.trailingAnchor.constraint(equalTo: holder.trailingAnchor, constant: -14),
            view.centerYAnchor.constraint(equalTo: holder.centerYAnchor),
        ])
        return holder
    }

    /// The shortcut as a menu shows it: ⌃⌥⇧⌘ then the key, upper-cased.
    static func shortcut(_ item: NSMenuItem) -> String {
        guard !item.keyEquivalent.isEmpty else { return "" }
        let mask = item.keyEquivalentModifierMask
        var out = ""
        if mask.contains(.control) { out += "\u{2303}" }
        if mask.contains(.option) { out += "\u{2325}" }
        if mask.contains(.shift) { out += "\u{21E7}" }
        if mask.contains(.command) { out += "\u{2318}" }
        let key: String
        switch item.keyEquivalent {
        case "\r": key = "\u{21A9}"
        case "\u{8}", "\u{7F}": key = "\u{232B}"
        case "\t": key = "\u{21E5}"
        case " ": key = "Space"
        default: key = item.keyEquivalent.uppercased()
        }
        return out + key
    }
}
#endif
