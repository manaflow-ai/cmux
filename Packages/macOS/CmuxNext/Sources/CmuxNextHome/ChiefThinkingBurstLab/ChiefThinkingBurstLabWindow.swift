public import AppKit
import SwiftUI

/// The Chief Thinking & Burst Lab: five directions for Chief's thinking states, tool calls and
/// burst-texting acknowledgement, side by side and driven by one composer.
/// Opened from the Command Palette (`Chief Thinking & Burst Lab`) or `Debug > Chief Thinking & Burst Lab`.
/// `⌃⌥1`–`⌃⌥5` zoom into one direction, `⌃⌥0` shows all five again, `⌘[` and `⌘]` step through
/// them while zoomed, Esc closes the trace inspector.
@MainActor
public final class ChiefThinkingBurstLabWindow: NSObject, NSWindowDelegate {
    static let identifier = NSUserInterfaceItemIdentifier("cmux.home.chiefThinkingBurstLab")

    private let window: NSWindow
    private let store: ChiefThinkingBurstLabStore
    private let tracePanel: ChiefTraceFloatingPanel

    /// Opens the lab with all five directions side by side. `style` (1 to 5) zooms into one
    /// direction, `burstMode` (0 to 2) picks the burst strategy, `dark` forces the appearance.
    public static func show(style: Int? = nil, burstMode: Int? = nil, dark: Bool? = nil) {
        let existing = NSApp.windows.first { $0.identifier == identifier }
        let lab = (existing?.contentView as? ChiefThinkingBurstLabHostView)?.owner
            ?? ChiefThinkingBurstLabWindow()

        if let style, let direction = LabDirection(rawValue: style) {
            lab.store.zoom(into: direction)
        }
        if let burstMode, let parsed = LabBurstMode(rawValue: burstMode) {
            lab.store.burstMode = parsed
        }
        if let dark {
            lab.store.appearanceMode = dark ? .dark : .light
        }
        lab.window.makeKeyAndOrderFront(nil)
    }

    private override init() {
        store = ChiefThinkingBurstLabStore()
        tracePanel = ChiefTraceFloatingPanel(store: store)
        let visible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1560, height: 900)
        let width = min(1560, max(1080, visible.width - 40))
        let height = min(860, max(660, visible.height - 60))
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        super.init()

        window.identifier = Self.identifier
        window.title = "Chief Thinking & Burst Lab"
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 920, height: 600)
        window.delegate = self

        let hostView = ChiefThinkingBurstLabHostView()
        hostView.owner = self

        let hosting = NSHostingView(rootView: ChiefThinkingBurstLabView(store: store))
        hosting.translatesAutoresizingMaskIntoConstraints = false
        hosting.focusRingType = .none
        hostView.addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.leadingAnchor.constraint(equalTo: hostView.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: hostView.trailingAnchor),
            hosting.topAnchor.constraint(equalTo: hostView.topAnchor),
            hosting.bottomAnchor.constraint(equalTo: hostView.bottomAnchor),
        ])

        window.contentView = hostView
        window.center()

        store.onAppearanceChange = { [weak self] mode in
            self?.applyAppearance(mode)
        }
        store.onOpenInspector = { [weak self] request in
            guard let self else { return }
            self.tracePanel.show(request, over: self.window)
        }
        store.onCloseInspector = { [weak self] in
            self?.tracePanel.close()
        }
    }

    private func applyAppearance(_ mode: LabAppearanceMode) {
        let appearance: NSAppearance? = switch mode {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
        window.appearance = appearance
        tracePanel.updateAppearance(appearance)
    }

    func handleKeyEquivalent(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == [.control, .option], let characters = event.charactersIgnoringModifiers, let digit = Int(characters) {
            if digit == 0 {
                store.layoutMode = .sideBySide
                return true
            }
            if let direction = LabDirection(rawValue: digit) {
                store.zoom(into: direction)
                return true
            }
        }
        if flags == .command, store.layoutMode == .single {
            switch event.charactersIgnoringModifiers {
            case "[":
                store.stepDirection(-1)
                return true
            case "]":
                store.stepDirection(1)
                return true
            default:
                break
            }
        }
        if event.keyCode == 53, tracePanel.isVisible { // Esc
            tracePanel.close()
            return true
        }
        return false
    }

    /// The drawer's frame comes from the window's: it does not follow a resize, so it closes.
    public func windowWillStartLiveResize(_ notification: Notification) {
        tracePanel.closeNow()
    }

    public func windowWillMiniaturize(_ notification: Notification) {
        tracePanel.closeNow()
    }

    public func windowWillClose(_ notification: Notification) {
        tracePanel.closeNow()
        store.tearDown()
        (window.contentView as? ChiefThinkingBurstLabHostView)?.owner = nil
    }
}

private final class ChiefThinkingBurstLabHostView: NSView {
    var owner: ChiefThinkingBurstLabWindow?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let owner, owner.handleKeyEquivalent(event) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
