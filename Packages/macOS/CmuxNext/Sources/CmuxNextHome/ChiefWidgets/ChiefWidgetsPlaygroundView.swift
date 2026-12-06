#if DEBUG
import AppKit
import CmuxHomeCore
import CmuxNextDesign

/// DEBUG ONLY (Chief Widgets Gallery): the picker chrome (use case, variant, look) over the stage:
/// one chat column per look, each on a wallpaper so the glass has something to bend. Cmd-[ and
/// Cmd-] step through the use cases; Cmd-1 to Cmd-3 pick a variant. Every change rebuilds the stage
/// from the model (a few dozen views).
final class ChiefWidgetsPlaygroundView: NSView {
    private let model: ChiefWidgetsPlaygroundModel
    /// The playground that owns the window, kept alive while the window is open.
    var owner: AnyObject?
    private let reloadWindow: @MainActor () -> Void

    init(model: ChiefWidgetsPlaygroundModel, reload: @escaping @MainActor () -> Void) {
        self.model = model
        reloadWindow = reload
        super.init(frame: NSRect(x: 0, y: 0, width: 1080, height: 760))
        reload()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }

    func reload() {
        let looks: [ChiefWidgetInk] = switch model.look {
        case .both: [.light, .dark]
        case .light: [.light]
        case .dark: [.dark]
        }
        let stage = cwStack(looks.map(column), .horizontal, spacing: 0, alignment: .top, fill: true)
        stage.setContentHuggingPriority(.init(1), for: .vertical)
        let root = cwColumn([chrome(), stage], spacing: 0)
        subviews = [root]
        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: topAnchor), root.leadingAnchor.constraint(equalTo: leadingAnchor),
            root.trailingAnchor.constraint(equalTo: trailingAnchor), root.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    /// One look: the wallpaper, Chief's line, the card, and the reply a tap sent.
    private func column(_ ink: ChiefWidgetInk) -> NSView {
        let backdrop = ChiefWidgetsBackdrop(dark: ink.dark)
        let builder = ChiefWidgetCardBuilder(ink: ink, activeLook: nil) { [weak self] reply in
            self?.model.sent = reply
            self?.reloadWindow()
        }
        let avatar = cwRowStack([cwSymbol("sparkle", ink.secondary, size: 11), cwLabel("Chief", ink.caption, ink.secondary)], spacing: 4)
        var parts: [NSView] = [avatar, cwLeadBubble(model.current.lead, ink: ink, activeLook: nil), builder.make(model.current.widget)]
        if let sent = model.sent {
            let reply = cwLabel("You → Chief: “\(sent)”", ink.detail, ink.text)
            parts.append(cwRowStack([cwSpacer(), cwBox(reply, fill: ink.accent.withAlphaComponent(ink.dark ? 0.3 : 0.16), radius: 12,
                                                       padding: NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10))]))
        }
        let chat = cwStack(parts, .vertical, spacing: 8)
        chat.alignment = .leading
        backdrop.addSubview(chat)
        backdrop.appearance = ink.appearance
        NSLayoutConstraint.activate([
            chat.topAnchor.constraint(equalTo: backdrop.topAnchor, constant: 28),
            chat.leadingAnchor.constraint(equalTo: backdrop.leadingAnchor, constant: 40),
            chat.widthAnchor.constraint(equalToConstant: ChiefWidgetMetrics.width),
            chat.bottomAnchor.constraint(lessThanOrEqualTo: backdrop.bottomAnchor, constant: -20),
        ])
        backdrop.setAccessibilityIdentifier("chiefWidgets.stage.\(ink.dark ? "dark" : "light")")
        return backdrop
    }

    private func chrome() -> NSView {
        let all = ChiefWidgetCatalog.all
        let picker = NSPopUpButton(frame: .zero, pullsDown: false)
        picker.addItems(withTitles: all.map { "\($0.rank). \($0.title)" })
        picker.selectItem(at: model.index)
        picker.target = self
        picker.action = #selector(pickUseCase(_:))
        picker.translatesAutoresizingMaskIntoConstraints = false
        let variants = NSSegmentedControl(labels: model.useCase.variants.map(\.name), trackingMode: .selectOne,
                                          target: self, action: #selector(pickVariant(_:)))
        variants.selectedSegment = min(model.variant, model.useCase.variants.count - 1)
        variants.translatesAutoresizingMaskIntoConstraints = false
        let looks = NSSegmentedControl(labels: ["Both", "Light", "Dark"], trackingMode: .selectOne, target: self,
                                       action: #selector(pickLook(_:)))
        looks.selectedSegment = model.look.rawValue
        looks.translatesAutoresizingMaskIntoConstraints = false
        let useCase = model.useCase
        let facts = cwLabel("For: \(useCase.purpose)  ·  Look at: \(useCase.lookAt)", Typography.system(size: TypeScale.caption),
                            .secondaryLabelColor, lines: 2)
        let top = cwRowStack([picker, variants, cwSpacer(), looks], spacing: 10)
        let column = cwColumn([top, facts], spacing: 6)
        let pad = NSView()
        pad.translatesAutoresizingMaskIntoConstraints = false
        pad.addSubview(column)
        NSLayoutConstraint.activate([
            column.topAnchor.constraint(equalTo: pad.topAnchor, constant: 10), column.bottomAnchor.constraint(equalTo: pad.bottomAnchor, constant: -10),
            column.leadingAnchor.constraint(equalTo: pad.leadingAnchor, constant: 14),
            column.trailingAnchor.constraint(equalTo: pad.trailingAnchor, constant: -14),
        ])
        return pad
    }

    @objc private func pickUseCase(_ sender: NSPopUpButton) {
        model.index = max(0, sender.indexOfSelectedItem)
        model.variant = 0
        model.sent = nil
        reloadWindow()
    }

    @objc private func pickVariant(_ sender: NSSegmentedControl) {
        model.variant = max(0, sender.selectedSegment)
        model.sent = nil
        reloadWindow()
    }

    @objc private func pickLook(_ sender: NSSegmentedControl) {
        model.look = ChiefWidgetsPlaygroundModel.Look(rawValue: sender.selectedSegment) ?? .both
        reloadWindow()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
              let key = event.charactersIgnoringModifiers else { return super.performKeyEquivalent(with: event) }
        if key == "[" || key == "]" {
            model.step(key == "]" ? 1 : -1)
        } else if let number = Int(key), (1...3).contains(number) {
            model.variant = min(number - 1, model.useCase.variants.count - 1)
        } else {
            return super.performKeyEquivalent(with: event)
        }
        reloadWindow()
        return true
    }
}

/// DEBUG ONLY: a chat wallpaper (soft color fields) behind a column, so the cards' glass shows.
final class ChiefWidgetsBackdrop: NSView {
    private let dark: Bool

    init(dark: Bool) {
        self.dark = dark
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        (dark ? NSColor(srgbRed: 0.07, green: 0.08, blue: 0.11, alpha: 1) : NSColor(srgbRed: 0.95, green: 0.95, blue: 0.97, alpha: 1)).setFill()
        bounds.fill()
        // Three soft fields of color, like a painting behind the chat.
        let fields: [(CGFloat, CGFloat, CGFloat, NSColor)] = [
            (0.15, 0.25, 0.55, NSColor(srgbRed: 0.35, green: 0.55, blue: 1.0, alpha: 1)),
            (0.85, 0.45, 0.5, NSColor(srgbRed: 1.0, green: 0.55, blue: 0.35, alpha: 1)),
            (0.45, 0.9, 0.6, NSColor(srgbRed: 0.6, green: 0.4, blue: 0.95, alpha: 1)),
        ]
        for (x, y, size, color) in fields {
            let radius = max(bounds.width, bounds.height) * size
            let center = NSPoint(x: bounds.width * x, y: bounds.height * y)
            let gradient = NSGradient(colors: [color.withAlphaComponent(dark ? 0.42 : 0.38), color.withAlphaComponent(0)])
            gradient?.draw(fromCenter: center, radius: 0, toCenter: center, radius: radius, options: [])
        }
    }
}
#endif
