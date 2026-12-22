public import AppKit
import CmuxNextActions
import CmuxNextDesign
public import Quartz

/// What ``OfficeQuickLook`` asks of the system Quick Look panel; tests pass a stand-in.
@MainActor
public protocol OfficeQuickLookPanel: AnyObject {
    /// Makes `source` the panel's data source and delegate, or lets go of them (nil).
    func attach(_ source: OfficeQuickLook?)
    /// Whether `source` is still the panel's data source (no responder took the panel over).
    func isAttached(_ source: OfficeQuickLook) -> Bool
    func reloadData()
    /// Shows the panel; `takesKey`: it takes the keyboard too (the person's own open).
    func show(takesKey: Bool)
}

extension QLPreviewPanel: OfficeQuickLookPanel {
    public func attach(_ source: OfficeQuickLook?) {
        dataSource = source
        delegate = source
    }

    public func isAttached(_ source: OfficeQuickLook) -> Bool {
        (dataSource as AnyObject?) === source
    }

    public func show(takesKey: Bool) {
        if takesKey { FocusRoute(.person, "the person opened an Office file").makeKey(self, front: true) } else { orderFront(nil) }
    }
}

/// The system Quick Look panel for a local Office document opened through cmux's file route.
///
/// The panel is shared: a responder that answers `acceptsPreviewPanelControl` (a Files pane, for
/// Space) takes it over in `beginPreviewPanelControl` and sets its own source. This source holds
/// the panel only from ``show(_:takesKey:)`` until the panel closes or another controller takes
/// it, and then lets go of the file, so no stale URL is kept or shown.
@MainActor
public final class OfficeQuickLook: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    public private(set) var file: URL?
    private let panel: @MainActor () -> (any OfficeQuickLookPanel)?
    private weak var attached: (any OfficeQuickLookPanel)?

    public init(panel: @escaping @MainActor () -> (any OfficeQuickLookPanel)? = { QLPreviewPanel.shared() }) {
        self.panel = panel
    }

    /// Shows `file`. `takesKey`: the person chose the open, so the panel takes the keyboard;
    /// otherwise (an agent's `file.open`, a script's `cmux file open`) it shows in the background
    /// as every other file route does, and the keyboard stays where the person is typing.
    public func show(_ file: URL, takesKey: Bool) {
        guard let panel = panel() else { return }
        self.file = file
        attached = panel
        panel.attach(self)
        panel.reloadData()
        panel.show(takesKey: takesKey)
    }

    /// A file route's open (`FilePageOpener`): no tab is made, so the open ends in place (`then`,
    /// once) and nothing is placed. Only the person's own open (`userChose`, in a run that may
    /// change the view) gives the panel the keyboard. Returns no refusal.
    public func open(_ file: URL, userChose: Bool, then shownInPlace: (@MainActor () -> Void)?) -> String? {
        show(file, takesKey: userChose && ActionRunScope.viewChangeAllowed())
        shownInPlace?()
        return nil
    }

    /// Why an Office document does not open in a pane no window shows: Quick Look has no tab, and
    /// it shows only on screen (an off-screen agent workspace keeps the view unchanged).
    public nonisolated static func offScreenRefusal(_ name: String) -> String {
        String(format: String(localized: "agentPane.quickLook.onScreenOnly",
                              defaultValue: "“%@” opens in Quick Look, not in a tab, so it opens only in a workspace on screen.",
                              bundle: .localizedModule), name)
    }

    /// The panel closed or was handed to another controller: forget the file.
    private func release() {
        if let attached, attached.isAttached(self) { attached.attach(nil) }
        attached = nil
        file = nil
    }

    // QLPreviewPanel asks its data source and delegate on the main thread.
    public func numberOfPreviewItems(in panel: QLPreviewPanel?) -> Int {
        guard let attached, attached.isAttached(self) else { release(); return 0 }
        return file == nil ? 0 : 1
    }

    public func previewPanel(_ panel: QLPreviewPanel?, previewItemAt index: Int) -> (any QLPreviewItem)? {
        index == 0 ? file as NSURL? : nil
    }

    /// The panel's window delegate: it closed (Escape or its close button).
    public func windowWillClose(_ notification: Notification) {
        release()
    }
}
