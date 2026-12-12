#if DEBUG
public import AppKit
import CmuxHomeCore
import CmuxNextDesign

/// DEBUG ONLY: Debug > Chief Widgets Gallery (`home.chiefWidgetsPlayground`; user 2026-12-05: "think
/// of a lot more widgets for chief like generative UI type things, and options things … more liquid
/// glassy … do mocks and take screenshots"). Every use case of ``ChiefWidgetCatalog`` (57, ranked by how
/// often it came up in Chief's chat and how much a card helps), each variant drawn by the real AppKit
/// renderer in the app's glass, light and dark side by side over a chat wallpaper. Buttons are live:
/// a tap shows the reply the card would send to Chief. Labels are DEV-only English, as the other
/// playgrounds' are. Design: plans/cmux-next/chief-widgets-DESIGN.md.
@MainActor
public final class ChiefWidgetsPlayground: NSObject, NSWindowDelegate {
    static let identifier = NSUserInterfaceItemIdentifier("cmux.home.chiefWidgetsPlayground")

    private let model = ChiefWidgetsPlaygroundModel()
    private let window: NSWindow

    /// Shows the gallery (one window), on use case `widget` (its rank, 1 to 57), `variant` (1 to 3) and
    /// look (`dark` true: dark only, false: light only); nil keeps what it shows. With no arguments at
    /// all it shows both looks.
    public static func show(widget: Int?, variant: Int?, dark: Bool?) {
        // The open window's view owns its playground: no static state.
        let shown = NSApp.windows.first { $0.identifier == identifier }
        let playground = (shown?.contentView as? ChiefWidgetsPlaygroundView)?.owner as? ChiefWidgetsPlayground
            ?? ChiefWidgetsPlayground()
        if widget == nil, variant == nil, dark == nil { playground.model.look = .both }
        playground.model.select(rank: widget, variant: variant, dark: dark)
        playground.reload()
        playground.window.makeKeyAndOrderFront(nil)
    }

    private override init() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1080, height: 760),
                          styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        super.init()
        window.identifier = Self.identifier
        window.title = "Chief Widgets Gallery"
        window.isReleasedWhenClosed = false
        window.delegate = self
        let view = ChiefWidgetsPlaygroundView(model: model, reload: { [weak self] in self?.reload() })
        view.owner = self
        window.contentView = view
        window.center()
    }

    private func reload() {
        (window.contentView as? ChiefWidgetsPlaygroundView)?.reload()
        let width: CGFloat = model.look == .both ? 1080 : 580
        if abs(window.contentLayoutRect.width - width) > 1 {
            window.setContentSize(NSSize(width: width, height: 760))
        }
    }

    public func windowWillClose(_ notification: Notification) {
        (window.contentView as? ChiefWidgetsPlaygroundView)?.owner = nil
    }
}

/// DEBUG ONLY: what the gallery shows.
@MainActor
final class ChiefWidgetsPlaygroundModel {
    enum Look: Int, CaseIterable { case both, light, dark }

    var index = 0
    var variant = 0
    var look: Look = .both
    /// The reply the last tapped button would send to Chief.
    var sent: String?

    var useCase: ChiefWidgetUseCase { ChiefWidgetCatalog.all[index] }
    var current: ChiefWidgetUseCase.Variant { useCase.variants[min(variant, useCase.variants.count - 1)] }

    func select(rank: Int?, variant: Int?, dark: Bool?) {
        if let rank, let found = ChiefWidgetCatalog.all.firstIndex(where: { $0.rank == rank }) {
            index = found
            self.variant = 0
            sent = nil
        }
        if let variant { self.variant = max(0, min(variant - 1, useCase.variants.count - 1)) }
        if let dark { look = dark ? .dark : .light }
    }

    func step(_ delta: Int) {
        let count = ChiefWidgetCatalog.all.count
        index = (index + delta + count) % count
        variant = 0
        sent = nil
    }
}
#endif
