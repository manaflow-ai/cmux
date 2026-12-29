public import AppKit
import CmuxNextDesign

/// The permission card (gallery variant A, "Context card", Recommended):
/// who asks, the grant in plain words, the agent's reason, the person's
/// prompt, a gray warning row when they do not fit, and Deny ⎋ / Continue ↩.
/// After Continue it turns into the guide in place: the app tile to drag
/// into the list, or a line about the macOS prompt.
///
/// It draws a ``PendingPermissionRequest`` value and reports presses
/// through closures; it holds no reference to the request store.
public final class PermissionRequestCardView: NSView {
    private struct ColorKey: Equatable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        init?(_ color: NSColor) {
            guard let resolved = color.usingColorSpace(.extendedSRGB) else { return nil }
            red = resolved.redComponent
            green = resolved.greenComponent
            blue = resolved.blueComponent
            alpha = resolved.alphaComponent
        }
    }

    private struct RenderKey: Equatable {
        let request: PendingPermissionRequest?
        let waiting: Int
        let granted: PendingPermissionRequest?
        let primary: ColorKey
        let secondary: ColorKey
        let tertiary: ColorKey
        let scale: CGFloat
        let userScale: CGFloat
        let dragURL: URL?
    }

    /// The card's width (points).
    public static let width: CGFloat = 420
    /// Points from the card's edge to its content and buttons, the same on every side.
    static let padding: CGFloat = 16
    /// The card's corner, concentric with its buttons ``padding`` in (Lawrence 2026-11-15: "all dialogs needs
    /// concentric padding with buttons inside").
    static var cardCornerRadius: CGFloat { Metrics.buttonContainer(padding: padding).outerRadius }

    /// Deny, Continue and Close presses.
    public struct Actions {
        public var deny: () -> Void
        public var proceed: () -> Void
        public var close: () -> Void

        public init(deny: @escaping () -> Void, proceed: @escaping () -> Void, close: @escaping () -> Void) {
            self.deny = deny
            self.proceed = proceed
            self.close = close
        }
    }

    private let strings = PermissionStrings()
    private let actions: Actions
    private let appURL: (PermissionKind) -> URL?
    private let stack = NSStackView()
    /// The card shows the guide (Esc closes it, Return does nothing).
    private var isGuiding = false
    private var lastInputs: (request: PendingPermissionRequest?, waiting: Int, granted: PendingPermissionRequest?)?
    private var appliedRenderKey: RenderKey?
    var onRenderRebuild: (@MainActor () -> Void)?

    /// - Parameters:
    ///   - actions: what the buttons do.
    ///   - appURL: the app that gets a grant (cmux, or the Computer Use helper), for the drag tile.
    public init(actions: Actions, appURL: @escaping (PermissionKind) -> URL?) {
        self.actions = actions
        self.appURL = appURL
        super.init(frame: NSRect(x: 0, y: 0, width: Self.width, height: 10))
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        // One padding on every side, the panel's corner rounded from it (``PermissionRequestPanel``).
        let padding = Self.padding
        stack.edgeInsets = NSEdgeInsets(top: padding, left: padding, bottom: padding, right: padding)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            widthAnchor.constraint(equalToConstant: Self.width),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") } // crash-allow: never decoded from a nib

    /// Draws `request` (nil: the short "Granted" confirm of `granted`).
    ///
    /// - Parameters:
    ///   - request: the request the card shows.
    ///   - waiting: how many more requests wait behind it.
    ///   - granted: the request that just ended granted, drawn when `request` is nil.
    public func render(_ request: PendingPermissionRequest?, waiting: Int, granted: PendingPermissionRequest? = nil) {
        lastInputs = (request, waiting, granted)
        let scale = window?.backingScaleFactor ?? 2
        performWithTheme {
            let primary = Palette.textPrimary
            let secondary = Palette.textSecondary
            let tertiary = Palette.textTertiary
            let key: RenderKey?
            if let primaryKey = ColorKey(primary),
               let secondaryKey = ColorKey(secondary),
               let tertiaryKey = ColorKey(tertiary) {
                let dragURL: URL?
                if let request, request.phase == .guiding {
                    let grant = request.guidingGrant ?? request.request.kind.grants[0]
                    dragURL = grant.usesDragHelper ? appURL(grant) : nil
                } else {
                    dragURL = nil
                }
                key = RenderKey(
                    request: request,
                    waiting: waiting,
                    granted: granted,
                    primary: primaryKey,
                    secondary: secondaryKey,
                    tertiary: tertiaryKey,
                    scale: scale,
                    userScale: Typography.userScale,
                    dragURL: dragURL
                )
            } else {
                key = nil
            }
            if let key, appliedRenderKey == key { return }
            for view in stack.arrangedSubviews { stack.removeArrangedSubview(view); view.removeFromSuperview() }
            isGuiding = request?.phase == .guiding
            guard let request else {
                if let granted {
                    add(label(strings.title(granted.request.kind), size: TypeScale.title, weight: TypeScale.emphasis, color: primary))
                    add(label("✓ " + strings.granted, size: TypeScale.body, color: secondary))
                }
                appliedRenderKey = key
                onRenderRebuild?()
                return
            }
            let requester = request.request.requester
            var who = strings.agentLine(requester)
            if requester.isClaimed { who += " · " + strings.claimed }
            add(label(who, size: TypeScale.caption, weight: TypeScale.emphasis, color: secondary))
            add(label(strings.title(request.request.kind), size: TypeScale.title, weight: TypeScale.emphasis, color: primary))
            add(label(strings.summary(request.request.kind), size: TypeScale.detail, color: secondary))
            switch request.phase {
            case .asking: renderAsking(request, waiting: waiting, primary: primary, tertiary: tertiary)
            case .guiding: renderGuiding(request, primary: primary)
            }
            appliedRenderKey = key
            onRenderRebuild?()
        }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        rerenderIfNeeded()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        rerenderIfNeeded()
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        rerenderIfNeeded()
    }

    private func rerenderIfNeeded() {
        guard let lastInputs else { return }
        render(lastInputs.request, waiting: lastInputs.waiting, granted: lastInputs.granted)
    }

    private func renderAsking(_ request: PendingPermissionRequest, waiting: Int, primary: NSColor, tertiary: NSColor) {
        add(section(strings.why, "“" + request.request.reason + "”", titleColor: tertiary, bodyColor: primary))
        if let prompt = request.request.prompt, !prompt.isEmpty {
            add(section(strings.youAsked, prompt, titleColor: tertiary, bodyColor: primary))
        } else {
            add(label(strings.noPrompt, size: TypeScale.detail, color: tertiary))
        }
        if request.reasonCheck == .unclear {
            add(label("⚠︎ " + strings.unclear, size: TypeScale.detail, weight: TypeScale.emphasis, color: primary, lines: 3))
        }
        let deny = CmuxDialogButtonView(CmuxDialogButton(id: "deny", title: strings.deny, role: .cancel), hint: .escape, keycap: true,
                                        target: self, action: #selector(denyPressed))
        let proceed = CmuxDialogButtonView(CmuxDialogButton(id: "continue", title: strings.proceed, role: .default), hint: .return, keycap: true,
                                           target: self, action: #selector(continuePressed))
        var row: [NSView] = []
        if waiting > 0 { row.append(label(strings.more(waiting), size: TypeScale.caption, color: tertiary)) }
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        row += [spacer, deny, proceed]
        add(buttonRow(row))
    }

    private func renderGuiding(_ request: PendingPermissionRequest, primary: NSColor) {
        let grant = request.guidingGrant ?? request.request.kind.grants[0]
        if grant.usesDragHelper, let url = appURL(grant) {
            add(label(strings.dragGuide(PermissionAppTile.displayName(url)), size: TypeScale.detail, color: primary, lines: 2))
            add(PermissionAppTile(appURL: url, computerUseHelper: grant.heldByComputerUseHelper))
        } else {
            add(label(strings.promptGuide, size: TypeScale.detail, color: primary, lines: 2))
        }
        let close = CmuxDialogButtonView(CmuxDialogButton(id: "close", title: strings.close, role: .cancel), hint: .escape, keycap: true,
                                         target: self, action: #selector(closePressed))
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        add(buttonRow([spacer, close]))
    }

    // MARK: Pieces

    private func add(_ view: NSView) {
        stack.addArrangedSubview(view)
        if view is NSStackView { view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32).isActive = true }
    }

    private func label(_ text: String, size: CGFloat, weight: NSFont.Weight = TypeScale.regular, color: NSColor,
                       lines: Int = 4) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = .systemFont(ofSize: size, weight: weight)
        field.textColor = color
        field.maximumNumberOfLines = lines
        field.lineBreakMode = .byTruncatingTail
        field.preferredMaxLayoutWidth = Self.width - 32
        return field
    }

    private func section(_ title: String, _ body: String, titleColor: NSColor, bodyColor: NSColor) -> NSStackView {
        let column = NSStackView(views: [label(title, size: TypeScale.caption, weight: TypeScale.emphasis, color: titleColor),
                                         label(body, size: TypeScale.body, color: bodyColor, lines: 3)])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 2
        return column
    }

    private func buttonRow(_ views: [NSView]) -> NSStackView {
        let row = NSStackView(views: views)
        row.orientation = .horizontal
        row.spacing = 8
        row.alignment = .centerY
        return row
    }

    // MARK: Keys and presses

    @objc private func denyPressed() { actions.deny() }
    @objc private func continuePressed() { actions.proceed() }
    @objc private func closePressed() { actions.close() }

    /// Esc denies (or closes the guide); Return continues. Only once the
    /// person clicked into the card: the panel never takes the keyboard by itself.
    override public func cancelOperation(_ sender: Any?) {
        isGuiding ? actions.close() : actions.deny()
    }

    override public func keyDown(with event: NSEvent) {
        if !isGuiding, event.keyCode == 36 || event.keyCode == 76 { return actions.proceed() } // Return, keypad Enter
        super.keyDown(with: event)
    }

    override public var acceptsFirstResponder: Bool { true }
    override public func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
