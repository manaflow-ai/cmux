import AppKit
import CmuxNextActions
import CmuxNextApps

/// The app panes (`app:<id>` page tabs, ``AppPanePage``) a masked capture of a window meets: the
/// ones the caller may see (``AppPaneCaptureOwnership``), let through the mask, and why each other
/// one stays grey, so an agent is never left reading its own pane's mask as a blank pane.
@MainActor
struct AppPaneCapture {
    /// One app pane the capture covers, and why (`masked_app_panes`).
    struct Masked: Equatable {
        let app: String
        let why: AppPaneCaptureOwnership.Hidden
    }

    /// The views the mask lets through: each shown pane's page view and its content.
    private(set) var shown: Set<ObjectIdentifier> = []
    /// The app panes in the picture that stay grey, each app once, sorted by id.
    private(set) var masked: [Masked] = []

    /// The app panes on screen in `window` (inside `crop`, window coordinates, when given), judged
    /// for `invocation`'s capture by `hidden` (``AppPaneCaptureOwnership/hidden(_:from:)``).
    init(_ window: NSWindow, crop: NSRect?, hidden: (_ appID: String) -> AppPaneCaptureOwnership.Hidden?) {
        guard let root = window.contentView?.superview ?? window.contentView else { return }
        var grey: [String: AppPaneCaptureOwnership.Hidden] = [:]
        for pane in Self.panes(in: root) where !pane.isHiddenOrHasHiddenAncestor {
            let appID = String(pane.page.rawValue.dropFirst(Self.prefix.count))
            if let why = hidden(appID) {
                let rect = pane.convert(pane.bounds, to: nil)
                if crop.map(rect.intersects) ?? true { grey[appID] = why }
            } else {
                shown.insert(ObjectIdentifier(pane))
                shown.insert(ObjectIdentifier(pane.content))
            }
        }
        masked = grey.sorted { $0.key < $1.key }.map { Masked(app: $0.key, why: $0.value) }
    }

    /// For `invocation`'s capture with `apps`' records and claims.
    init(_ window: NSWindow, crop: NSRect?, for invocation: ActionInvocation, apps: AppsService) {
        self.init(window, crop: crop) { apps.appPaneOwners.hidden(apps.client.app($0), from: invocation) }
    }

    /// The run's `masked_app_panes`: `{app, why}` per grey app pane (`why`: ``AppPaneCaptureOwnership/Hidden``).
    var field: ActionResultValue {
        .array(masked.map { .object(["app": .string($0.app), "why": .string($0.why.rawValue)]) })
    }

    private static let prefix = "app:"

    /// Every app page view under `view`, outermost first (an app page holds no other).
    static func panes(in view: NSView) -> [InternalPageView] {
        if let page = view as? InternalPageView, page.page.rawValue.hasPrefix(prefix) { return [page] }
        return view.subviews.flatMap(panes(in:))
    }
}
