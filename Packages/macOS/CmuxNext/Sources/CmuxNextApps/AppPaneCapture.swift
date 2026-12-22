public import AppKit
public import CmuxNextActions

/// The app panes (`app:<id>` page tabs) a masked capture of a window meets: the ones the caller
/// may see (``AppPaneCaptureOwnership``), let through the mask, and why each other one stays
/// grey, so an agent is never left reading its own pane's mask as a blank pane.
@MainActor
public struct AppPaneCapture {
    /// One app pane the capture covers, and why (`masked_app_panes`).
    public struct Masked: Equatable, Sendable {
        public let app: String
        public let why: AppPaneCaptureOwnership.Hidden

        public init(app: String, why: AppPaneCaptureOwnership.Hidden) {
            self.app = app
            self.why = why
        }
    }

    /// The views the mask lets through: each shown pane's page view and its content.
    public private(set) var shown: Set<ObjectIdentifier> = []
    /// The app panes in the picture that stay grey, each app once, sorted by id.
    public private(set) var masked: [Masked] = []

    /// The app panes on screen in `window` (inside `crop`, window coordinates, when given).
    /// - Parameters:
    ///   - pane: the app id and content view of an app pane's page view, nil for any other view.
    ///   - hidden: why the capture covers app `id`'s pane (``AppPaneCaptureOwnership/hidden(_:from:)``), nil to show it.
    public init(_ window: NSWindow, crop: NSRect?, pane: (NSView) -> (app: String, content: NSView)?,
                hidden: (_ id: String) -> AppPaneCaptureOwnership.Hidden?) {
        var grey: [String: AppPaneCaptureOwnership.Hidden] = [:], seen: Set<ObjectIdentifier> = []
        func visit(_ view: NSView) {
            guard !view.isHidden else { return }
            guard let found = pane(view) else {
                view.subviews.forEach(visit)
                return
            }
            if let why = hidden(found.app) {
                if crop.map(view.convert(view.bounds, to: nil).intersects) ?? true { grey[found.app] = why }
            } else {
                seen.formUnion([ObjectIdentifier(view), ObjectIdentifier(found.content)])
            }
        }
        if let root = window.contentView?.superview ?? window.contentView { visit(root) }
        shown = seen
        masked = grey.sorted { $0.key < $1.key }.map { Masked(app: $0.key, why: $0.value) }
    }

    /// The page id prefix of an app's pane tab (`app:<id>`).
    public static let pagePrefix = "app:"

    /// The app id of page `id` when it is an app's pane (`app:<id>`), else nil.
    public static func appID(ofPage id: String) -> String? {
        id.hasPrefix(pagePrefix) ? String(id.dropFirst(pagePrefix.count)) : nil
    }

    /// The run's `masked_app_panes`: `{app, why}` per grey app pane (`why`: ``AppPaneCaptureOwnership/Hidden``).
    public var field: ActionResultValue {
        .array(masked.map { .object(["app": .string($0.app), "why": .string($0.why.rawValue)]) })
    }
}
