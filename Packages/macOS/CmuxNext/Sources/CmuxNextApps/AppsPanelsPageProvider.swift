public import AppKit
public import CmuxNextPages
public import CmuxNextSettings
import Foundation
import CmuxNextCompat
import UniformTypeIdentifiers

/// The narrow page bridge for app scenes a React page draws: Session Info sections today, and the
/// app pane, sidebar sections and hover cards (``AppMountSurface``) as their pages move to React.
/// It shares the AppsClient's transport callback, so panel scene events cannot replace the App
/// Store's event handling.
///
/// Ops: `list`, `route {key, tool | app+props}` (the daemon's chat widget for a tool call or a widget
/// part, `apps.chat_widgets.route`: the page mounts what it answers on the `chatWidget` surface),
/// `composer` (the composer's extension slash commands and mention providers, as the
/// daemon answers `apps.composer.list`), `mentions {query, prefix?, limit?}` (the extension `@` items
/// that match, as the daemon ranks them in `apps.composer.mentions`), `mount {surface, app, section?, context}` (answers `{mount_id, asset_base?}`),
/// `dispatch` and `reload {mount_id}` (both only from the person's own click or key), `layout
/// {mount_id, height}` and `unmount`. The `scene` stream carries each mount's ops batches (`{mount_id, revision, ops,
/// reset?}`, `revision` one more per batch sent for that mount, from 1; a mount's visible slice echoes it) and its
/// status, `{mount_id, status: loading|ready|failed|disconnected, reason?}`, as the host model has it.
/// The page's `__appbundle/<mount_id>/<path>` resources are the mount's bundle images.
///
/// Widgets (`cmux.widget/1`, the New Tab grid): `widgets.list {place?}`, `widgets.layout.edit
/// {place, edit, idempotency_key}` (only from the person's own click, drop or key: it is the user's
/// edit), `widgets.visible {mount_id, visible}` and `widgets.meters {}` pass through to the daemon's
/// `apps-store {op: "apps.widgets.*"}`; the daemon owns the layout, the sizes and the refresh budget,
/// and the page only draws. `widgets.visible` and `widgets.meters` reach only this page's own mounts.
/// The `widgets.changed` stream carries `apps-widgets-changed {revision, place}` (every page lists
/// again) and `widgets.health` carries this page's `apps-widget-health {mount_id, stale, reason?,
/// retry_ms?}`.
@MainActor
public final class AppsPanelsPageProvider: PagePanelsProvider, PageDynamicResourceSource {
    public static let namespace = PagePanelsConstants.namespace
    /// The dynamic prefix a page lists to show its mounts' bundle images (``resource(for:)``).
    public nonisolated static let bundlePrefix = PagePanelsConstants.bundlePrefix
    /// The largest bundle image served; a bigger file is a 404.
    nonisolated static let bundleImageLimit = 16 << 20

    let client: AppsClient
    var mounts: [String: AppMount] = [:]
    /// Scene ops of a mount that no subscriber heard yet (the page subscribes after `mount` answers).
    var unheard: [String: [AppSceneOp]] = [:]
    var sceneListeners: [UUID: (mountID: String?, callback: @MainActor (JSONValue) -> Void)] = [:]
    var changedListeners: [UUID: @MainActor (JSONValue) -> Void] = [:]
    var widgetsChangedListeners: [UUID: @MainActor (JSONValue) -> Void] = [:]
    var widgetHealthListeners: [UUID: (mountID: String?, callback: @MainActor (JSONValue) -> Void)] = [:]
    /// The status each mount's page last heard (or would hear on subscribe), so a status goes out once per change.
    var statuses: [String: AppSceneModel.Status] = [:]
    /// Each mount's drawn height, as its page last reported it (`layout`).
    var heights: [String: Double] = [:]
    /// Each mount's scene revision: the ops batches sent for it, resets included (status events do not count). A
    /// mount's `cmux.page.visibleSlice` echoes it (``sceneRevision(mountID:)``).
    var sceneRevisions: [String: Int] = [:]
    /// The page's visible-slice stream: one surface per mount (surface = mount id, revision = its scene revision).
    public let slices = PageVisibleSlices()
    /// The native view that draws `mountID`'s scene, as tall as it (a host that sizes a page frame per mount from
    /// ``onLayout``). Nil: the page scrolls the mount itself, and no slice is sent for it (the page draws it whole).
    public var mountView: (@MainActor (_ mountID: String) -> NSView?)?
    /// Each mount's slice, from its mount to its unmount.
    var sliceTrackers: [String: PageVisibleSliceTracker] = [:]
    /// Each mount's status watch (``follow(_:)``).
    var statusWatches: [String: Task<Void, Never>] = [:]
    /// Runs when a mount's reported height changes. No host reads it yet; the sidebar and hover
    /// card hosts size their page frames from it when they move to React.
    public var onLayout: (@MainActor (_ mountID: String, _ height: Double) -> Void)?
    /// The page serves ``bundlePrefix`` from this provider (its dynamic source answers through
    /// ``resource(for:)``): only then does a mount reply name an `asset_base`.
    public var servesBundleImages = false

    /// The route a page that may mount Session Info sections (the App Store page) adds.
    public static func route(_ client: AppsClient) -> PageRoute { PageRoute(prefix: namespace, provider: AppsPanelsPageProvider(client: client)) }

    /// This provider's routes: the panel ops and streams, and its mounts' visible slices (a page whose descriptor
    /// lists ``PageVisibleSlices/stream``).
    public var routes: [PageRoute] { [PageRoute(prefix: Self.namespace, provider: self), slices.route] }

    /// `mountID`'s view moved or scrolled: its slice goes out on the next display frame.
    public func needsSlice(mountID: String) { sliceTrackers[mountID]?.needsSlice() }

    /// Sends `mountID`'s slice now when it changed (a host already in its frame); returns whether it did.
    @discardableResult
    public func sendSliceNow(mountID: String) -> Bool { sliceTrackers[mountID]?.sendNow() ?? false }

    public init(client: AppsClient) {
        self.client = client
        client.observeEvents(owner: self) { [weak self] event in self?.handle(event) }
    }

    /// The page closed or reloaded: its mounts end; the provider stays for the next document.
    public func pageDidClose() {
        for mount in mounts.values { client.unmount(mount) }
        mounts.removeAll()
        unheard.removeAll()
        statuses.removeAll()
        heights.removeAll()
        sceneRevisions.removeAll()
        for tracker in sliceTrackers.values { tracker.stop() }
        sliceTrackers.removeAll()
        for watch in statusWatches.values { watch.cancel() }
        statusWatches.removeAll()
        sceneListeners.removeAll()
        changedListeners.removeAll()
        widgetsChangedListeners.removeAll()
        widgetHealthListeners.removeAll()
    }

    public func call(_ op: String, params: JSONValue, context: PageCallContext) async throws -> JSONValue {
        switch op {
        case Self.namespace + "list":
            do {
                let panels = try await client.sessionInfoPanels()
                return .object(["panels": .array(panels.map(panelJSON))])
            } catch {
                throw PageError.failed(error, code: "cmux.apps.panels.failed", retryable: true)
            }
        case Self.namespace + "route":
            do {
                return pageJSON(try await client.chatWidgetRoute(appJSON(params)))
            } catch {
                throw PageError.failed(error, code: "cmux.apps.panels.failed", retryable: true)
            }
        case Self.namespace + "composer":
            // The daemon decides what the composer lists; the page gets its reply as it is.
            do {
                return try await pageJSON(client.composerPlaces())
            } catch {
                throw PageError.failed(error, code: "cmux.apps.panels.failed", retryable: true)
            }
        case Self.namespace + "mentions":
            // The daemon matches and ranks the items; the page gets its reply as it is.
            guard let query = params["query"]?.stringValue else {
                throw PageError.invalidParams("query is required")
            }
            var args: [String: AppJSON] = ["query": .string(query)]
            if let prefix = params["prefix"]?.stringValue { args["prefix"] = .string(prefix) }
            if let limit = params["limit"]?.intValue { args["limit"] = .number(Double(limit)) }
            do {
                return try await pageJSON(client.composerMentions(.object(args)))
            } catch {
                throw PageError.failed(error, code: "cmux.apps.panels.failed", retryable: true)
            }
        case Self.namespace + "mount":
            return try await mount(params)
        case Self.namespace + "dispatch":
            guard context.userGesture else {
                throw PageError(code: PageNativeOp.userOnlyCode, message: "This app panel action can only be used by a person")
            }
            return try dispatch(params)
        case Self.namespace + "reload":
            guard context.userGesture else {
                throw PageError(code: PageNativeOp.userOnlyCode, message: "Reloading an app view can only be done by a person")
            }
            return try reload(params)
        case Self.namespace + "layout":
            return try layout(params)
        case Self.namespace + "unmount":
            return try unmount(params)
        case Self.namespace + "widgets.list":
            return try await widgetsList(params)
        case Self.namespace + "widgets.layout.edit":
            guard context.userGesture else {
                throw PageError(code: PageNativeOp.userOnlyCode, message: "Only a person can change where widgets are")
            }
            return try await widgetsEdit(params)
        case Self.namespace + "widgets.visible":
            return try widgetVisible(params)
        case Self.namespace + "widgets.meters":
            return try await widgetMeters()
        default:
            throw PageError.unknownOp(op)
        }
    }

    public func subscribe(_ stream: String, filter: JSONValue, context: PageCallContext,
                   onEvent: @escaping @MainActor (JSONValue) -> Void) async throws -> PageSubscription {
        let id = UUID()
        switch stream {
        case Self.namespace + "widgets.changed":
            widgetsChangedListeners[id] = onEvent
            return PageSubscription { [weak self] in self?.widgetsChangedListeners.removeValue(forKey: id) }
        case Self.namespace + "widgets.health":
            widgetHealthListeners[id] = (filter["mount_id"]?.stringValue, onEvent)
            return PageSubscription { [weak self] in self?.widgetHealthListeners.removeValue(forKey: id) }
        case Self.namespace + "scene", Self.namespace + "changed":
            break
        default:
            throw PageError.unknownOp(stream)
        }
        if stream == Self.namespace + "scene" {
            let mountID = filter["mount_id"]?.stringValue
            sceneListeners[id] = (mountID, onEvent)
            if let mountID, let ops = unheard.removeValue(forKey: mountID) {
                onEvent(sceneJSON(mountID: mountID, revision: nextSceneRevision(mountID), ops: ops, reset: true))
                needsSlice(mountID: mountID)
            }
            // The page subscribes after `mount` answers: it hears where the mount is now.
            if let mountID, let mount = mounts[mountID] {
                statuses[mountID] = mount.model.status
                onEvent(statusJSON(mountID: mountID, status: mount.model.status))
            }
            return PageSubscription { [weak self] in self?.sceneListeners.removeValue(forKey: id) }
        }
        changedListeners[id] = onEvent
        return PageSubscription { [weak self] in self?.changedListeners.removeValue(forKey: id) }
    }

    /// Mounts the app's implementation for `surface` (``AppMountSurface``), resolved as that surface's
    /// AppKit host resolves it; `section` names the section of a sidebar or Session Info mount.
    /// An app the mirror does not hold yet is listed again before the mount is refused (``AppsClient/listedApp(_:)``).
    private func mount(_ params: JSONValue) async throws -> JSONValue {
        guard let rawSurface = params["surface"]?.stringValue, let surface = AppMountSurface(rawValue: rawSurface),
              let app = params["app"]?.stringValue,
              let rawContext = params["context"], case .object = rawContext else {
            throw PageError.invalidParams("surface (pane, sidebarSection, hoverCard, sessionInfoSection, chatWidget, newTab or widget), app and object context are required")
        }
        let section = params["section"]?.stringValue
        guard let record = await client.listedApp(app), let implementation = surface.implementation(of: record, id: section) else {
            throw PageError(code: "cmux.apps.panels.not_found", message: "No \(surface.rawValue) of \(app)\(section.map { "#" + $0 } ?? "") shows")
        }
        let context = appJSON(rawContext)
        let mount = client.mount(app, implementation: implementation, surface: surface.rawValue, context: context.objectValue ?? [:])
        mounts[mount.id] = mount
        statuses[mount.id] = mount.model.status
        follow(mount)
        let mountID = mount.id
        sliceTrackers[mountID] = PageVisibleSliceTracker(surface: mountID, slices: slices, view: { [weak self] in self?.mountView?(mountID) },
                                                         measure: { [weak self] in self?.mountView?(mountID).map(PageVisibleSliceTracker.visiblePart(of:)) },
                                                         revision: { [weak self] in self?.sceneRevisions[mountID] ?? 0 })
        var reply: [String: JSONValue] = ["mount_id": .string(mount.id)]
        if servesBundleImages, mount.bundleDirectory != nil { reply["asset_base"] = .string("/\(Self.bundlePrefix)/\(mount.id)/") }
        return .object(reply)
    }

    /// The failure row's Reload: the mount's app runs its saved script again and every view of it redraws.
    private func reload(_ params: JSONValue) throws -> JSONValue {
        guard let mountID = params["mount_id"]?.stringValue else { throw PageError.invalidParams("mount_id is required") }
        guard let mount = mounts[mountID] else { throw PageError(code: "cmux.apps.panels.not_found", message: "No such mount") }
        mount.reload()
        return .object([:])
    }

    /// The page's drawn height of a mount, kept for a native host that sizes the page's frame.
    private func layout(_ params: JSONValue) throws -> JSONValue {
        guard let mountID = params["mount_id"]?.stringValue,
              let height = params["height"]?.doubleValue, height.isFinite, height >= 0 else {
            throw PageError.invalidParams("mount_id and a height of 0 or more are required")
        }
        guard mounts[mountID] != nil else { throw PageError(code: "cmux.apps.panels.not_found", message: "No such mount") }
        needsSlice(mountID: mountID)
        guard heights[mountID] != height else { return .object([:]) }
        heights[mountID] = height
        onLayout?(mountID, height)
        return .object([:])
    }

    /// The height `mountID`'s page last reported, nil before its first `layout`.
    public func reportedHeight(mountID: String) -> Double? { heights[mountID] }

    /// The revision of the last ops batch sent for `mountID` (0 before the first; nil for no such mount).
    public func sceneRevision(mountID: String) -> Int? { mounts[mountID] == nil ? nil : sceneRevisions[mountID] ?? 0 }

    /// The revision the next ops batch for `mountID` carries: one more than the last.
    func nextSceneRevision(_ mountID: String) -> Int {
        let revision = (sceneRevisions[mountID] ?? 0) + 1
        sceneRevisions[mountID] = revision
        return revision
    }

    private func dispatch(_ params: JSONValue) throws -> JSONValue {
        guard let mountID = params["mount_id"]?.stringValue,
              let node = params["node"]?.stringValue,
              let event = params["event"]?.stringValue else {
            throw PageError.invalidParams("mount_id, node and event are required")
        }
        guard let mount = mounts[mountID] else { throw PageError(code: "cmux.apps.panels.not_found", message: "No such mount") }
        let payload = appJSON(params["payload"] ?? .object([:]))
        mount.dispatch(node: node, event: event, payload: payload)
        return .object([:])
    }

    private func unmount(_ params: JSONValue) throws -> JSONValue {
        guard let mountID = params["mount_id"]?.stringValue else { throw PageError.invalidParams("mount_id is required") }
        guard let mount = mounts.removeValue(forKey: mountID) else { return .object([:]) }
        unheard.removeValue(forKey: mountID)
        statuses.removeValue(forKey: mountID)
        heights.removeValue(forKey: mountID)
        sceneRevisions.removeValue(forKey: mountID)
        sliceTrackers.removeValue(forKey: mountID)?.stop()
        statusWatches.removeValue(forKey: mountID)?.cancel()
        client.unmount(mount)
        return .object([:])
    }
}
