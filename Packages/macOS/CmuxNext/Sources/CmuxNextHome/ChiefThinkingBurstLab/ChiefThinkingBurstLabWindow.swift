public import AppKit
import MessagesLabHome
import SwiftUI

/// Interactive SwiftUI + macOS 26 Liquid Glass Lab for Chief's thinking states,
/// tool-call traces, and zero-latency iMessage burst texting.
/// Opened via Command Palette (`Chief Thinking & Burst Lab`).
/// Keyboard shortcuts: `⌃⌥1`–`⌃⌥5` switch prototypes instantly; `⌘[` / `⌘]` step between them.
@MainActor
public final class ChiefThinkingBurstLabWindow: NSObject, NSWindowDelegate {
    static let identifier = NSUserInterfaceItemIdentifier("cmux.home.chiefThinkingBurstLab")

    private let window: NSWindow
    private let store: ChiefThinkingBurstLabStore
    private let tracePanel: ChiefTraceFloatingPanel

    public static func show(style: Int? = nil, burstMode: Int? = nil, dark: Bool? = nil) {
        let existing = NSApp.windows.compactMap { ($0.contentView as? ChiefThinkingBurstLabHostView)?.owner }.first
        let lab = existing ?? ChiefThinkingBurstLabWindow()

        // The lab always opens on all five side by side; a `style` argument only marks which one Home uses.
        lab.store.layoutMode = .sideBySide
        if let style, let parsed = HomeThinkingPresentationStyle(rawValue: style) {
            lab.store.selectStyle(parsed)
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
        let defaultWidth = min(1560, max(1080, visible.width - 40))
        let defaultHeight = min(840, max(660, visible.height - 60))
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: defaultWidth, height: defaultHeight),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        super.init()

        window.identifier = Self.identifier
        window.title = "Chief Thinking & Burst Lab"
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 920, height: 620)
        window.delegate = self

        let hostView = ChiefThinkingBurstLabHostView()
        hostView.owner = self

        let hosting = NSHostingView(rootView: ChiefThinkingBurstLabView(store: store))
        hosting.translatesAutoresizingMaskIntoConstraints = false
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
        store.onOpenInspector = { [weak self] _, _ in
            guard let self else { return }
            self.tracePanel.show(relativeTo: self.window, appearance: self.window.appearance)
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
        // ⌃⌥1–⌃⌥5 jump straight to each of the 5 prototypes (zero animation delay).
        if flags == [.control, .option], let chars = event.charactersIgnoringModifiers, let digit = Int(chars),
           let style = HomeThinkingPresentationStyle(rawValue: digit) {
            store.selectStyle(style)
            return true
        }
        // ⌘[ and ⌘] step through the 5 prototypes, matching Agent Messages Playground.
        if flags == .command {
            switch event.charactersIgnoringModifiers {
            case "[":
                store.stepStyle(-1)
                return true
            case "]":
                store.stepStyle(1)
                return true
            default:
                break
            }
        }
        if event.keyCode == 53, tracePanel.isVisible { // Esc closes floating trace panel
            tracePanel.close()
            return true
        }
        return false
    }

    public func windowWillClose(_ notification: Notification) {
        store.tearDown()
        window.identifier = nil
        window.delegate = nil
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
