public import AppKit
public import CmuxNextApps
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
/// status, `{mount_id, status: loading|ready|failed|disconnected, reason?}`, as the host model has it,
/// and its kept view's refused save, `{mount_id, reload_failure: {reason}|null}`
/// (``AppSceneModel/reloadFailure``: the app's last saved script did not load, so a ready view still
/// draws the one before; null once a scene of a script that loaded replaces it), for every surface.
/// The page's `__appbundle/<mount_id>/<path>` resources are the mount's bundle images, and its
/// `__appsymbol/<name>.png` any SF Symbol a scene names, drawn as the native renderer draws it.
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
public final class AppsPanelsPageProvider: PageProvider, PageDynamicResourceSource {
    public static let namespace = "cmux.apps.panels."
    /// The dynamic prefix a page lists to show its mounts' bundle images (``resource(for:)``).
    public nonisolated static let bundlePrefix = "__appbundle"
    /// The dynamic prefix a page lists to draw any SF Symbol its scenes name (``AppSceneSymbolImages``).
    public nonisolated static let symbolPrefix = "__appsymbol"
    /// The largest bundle image served; a bigger file is a 404.
    nonisolated static let bundleImageLimit = 16 << 20

    private let client: AppsClient
    private var mounts: [String: AppMount] = [:]
    /// Scene ops of a mount that no subscriber heard yet (the page subscribes after `mount` answers).
    private var unheard: [String: [AppSceneOp]] = [:]
    private var sceneListeners: [UUID: (mountID: String?, callback: @MainActor (JSONValue) -> Void)] = [:]
    private var changedListeners: [UUID: @MainActor (JSONValue) -> Void] = [:]
    private var widgetsChangedListeners: [UUID: @MainActor (JSONValue) -> Void] = [:]
    private var widgetHealthListeners: [UUID: (mountID: String?, callback: @MainActor (JSONValue) -> Void)] = [:]
    /// The status each mount's page last heard (or would hear on subscribe), so a status goes out once per change.
    private var statuses: [String: AppSceneModel.Status] = [:]
    /// The refused save each mount's page last heard (or would hear on subscribe); absent for none.
    private var reloadFailures: [String: String] = [:]
    /// Each mount's drawn height, as its page last reported it (`layout`).
    private var heights: [String: Double] = [:]
    /// Each mount's scene revision: the ops batches sent for it, resets included (status events do not count). A
    /// mount's `cmux.page.visibleSlice` echoes it (``sceneRevision(mountID:)``).
    private var sceneRevisions: [String: Int] = [:]
    /// The page's visible-slice stream: one surface per mount (surface = mount id, revision = its scene revision).
    public let slices = PageVisibleSlices()
    /// The native view that draws `mountID`'s scene, as tall as it (a host that sizes a page frame per mount from
    /// ``onLayout``). Nil: the page scrolls the mount itself, and no slice is sent for it (the page draws it whole).
    public var mountView: (@MainActor (_ mountID: String) -> NSView?)?
    /// Each mount's slice, from its mount to its unmount.
    private var sliceTrackers: [String: PageVisibleSliceTracker] = [:]
    private let symbols = AppSceneSymbolImages()
    /// Each mount's status watch (``follow(_:)``).
    private var statusWatches: [String: Task<Void, Never>] = [:]
    /// Runs when a mount's reported height changes. No host reads it yet; the sidebar and hover
    /// card hosts size their page frames from it when they move to React.
    public var onLayout: (@MainActor (_ mountID: String, _ height: Double) -> Void)?
    /// The page serves ``bundlePrefix`` and ``symbolPrefix`` from this provider (its dynamic source
    /// answers through ``resource(for:)``): only then does a mount reply name an `asset_base` and a `symbol_base`.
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
        reloadFailures.removeAll()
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
                reloadFailures[mountID] = mount.model.reloadFailure
                if let reason = mount.model.reloadFailure { onEvent(reloadFailureJSON(mountID: mountID, reason: reason)) }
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
        reloadFailures[mount.id] = mount.model.reloadFailure
        follow(mount)
        let mountID = mount.id
        sliceTrackers[mountID] = PageVisibleSliceTracker(surface: mountID, slices: slices, view: { [weak self] in self?.mountView?(mountID) },
                                                         measure: { [weak self] in self?.mountView?(mountID).map(PageVisibleSliceTracker.visiblePart(of:)) },
                                                         revision: { [weak self] in self?.sceneRevisions[mountID] ?? 0 })
        var reply: [String: JSONValue] = ["mount_id": .string(mount.id)]
        if servesBundleImages, mount.bundleDirectory != nil { reply["asset_base"] = .string("/\(Self.bundlePrefix)/\(mount.id)/") }
        if servesBundleImages { reply["symbol_base"] = .string("/\(Self.symbolPrefix)/") }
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
    private func nextSceneRevision(_ mountID: String) -> Int {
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
        reloadFailures.removeValue(forKey: mountID)
        heights.removeValue(forKey: mountID)
        sceneRevisions.removeValue(forKey: mountID)
        sliceTrackers.removeValue(forKey: mountID)?.stop()
        statusWatches.removeValue(forKey: mountID)?.cancel()
        client.unmount(mount)
        return .object([:])
    }

    // MARK: Widgets

    /// `widgets.list {place?}`: the widgets the person can place and the layout, as the daemon answers.
    private func widgetsList(_ params: JSONValue) async throws -> JSONValue {
        var args: [String: AppJSON] = [:]
        if let place = params["place"] {
            guard let name = place.stringValue else { throw PageError.invalidParams("place is newtab or sidebar") }
            args["place"] = .string(name)
        }
        return try await widgetCall("apps.widgets.list", args: .object(args), origin: .script)
    }

    /// `widgets.layout.edit {place, edit, idempotency_key}`: the person's one edit (add, remove, resize,
    /// move, configure); the daemon checks it against the widget, saves it and tells every page.
    private func widgetsEdit(_ params: JSONValue) async throws -> JSONValue {
        guard let place = params["place"]?.stringValue, let edit = params["edit"], case .object = edit,
              let key = params["idempotency_key"]?.stringValue, !key.isEmpty else {
            throw PageError.invalidParams("place, an edit object and an idempotency_key are required")
        }
        let args: AppJSON = ["place": .string(place), "edit": appJSON(edit), "idempotency_key": .string(key)]
        return try await widgetCall("apps.widgets.layout.edit", args: args, origin: .user)
    }

    /// `widgets.visible {mount_id, visible}`: one of this page's widget tiles scrolled in or out, or
    /// the page was shown or hidden. Sent after the mount, on the client's mount chain.
    private func widgetVisible(_ params: JSONValue) throws -> JSONValue {
        guard let mountID = params["mount_id"]?.stringValue, let visible = params["visible"]?.boolValue else {
            throw PageError.invalidParams("mount_id and visible are required")
        }
        guard let mount = mounts[mountID] else { throw PageError(code: "cmux.apps.panels.not_found", message: "No such mount") }
        client.setWidgetVisible(mount, visible)
        return .object([:])
    }

    /// `widgets.meters {}`: this page's widget mounts with their refresh interval, ticks and held
    /// batches (the edit mode's meter). The daemon counts per connection; the page sees its own.
    private func widgetMeters() async throws -> JSONValue {
        let reply = try await widgetCall("apps.widgets.meters", args: .object([:]), origin: .script)
        let meters = (reply["meters"]?.arrayValue ?? []).filter { meter in
            meter["mount_id"]?.stringValue.map { mounts[$0] != nil } ?? false
        }
        return .object(["meters": .array(meters)])
    }

    private func widgetCall(_ op: String, args: AppJSON, origin: AppOrigin) async throws -> JSONValue {
        do {
            return try await pageJSON(client.widgets(op, args: args, origin: origin))
        } catch {
            throw PageError.failed(error, code: "cmux.apps.widgets.failed", retryable: op != "apps.widgets.layout.edit")
        }
    }

    private func handle(_ event: AppsTransportEvent) {
        switch event {
        case let .scene(mountID, ops, reset):
            guard mounts[mountID] != nil else { return }
            let listeners = sceneListeners.values.filter { $0.mountID == nil || $0.mountID == mountID }
            guard !listeners.isEmpty else {
                unheard[mountID] = reset ? ops : (unheard[mountID] ?? []) + ops
                return
            }
            let data = sceneJSON(mountID: mountID, revision: nextSceneRevision(mountID), ops: ops, reset: reset)
            for listener in listeners { listener.callback(data) }
            needsSlice(mountID: mountID)
        case .changed:
            for listener in changedListeners.values { listener(.null) }
        case let .widgetsChanged(revision, place):
            var value: [String: JSONValue] = [:]
            if let revision { value["revision"] = .number(Double(revision)) }
            if let place { value["place"] = .string(place) }
            for listener in widgetsChangedListeners.values { listener(.object(value)) }
        case let .widgetHealth(mountID, stale, reason, retryMilliseconds):
            // Only this page's own tiles: another page's widget is not drawn here.
            guard mounts[mountID] != nil else { break }
            var value: [String: JSONValue] = ["mount_id": .string(mountID), "stale": .bool(stale)]
            if let reason { value["reason"] = .string(reason) }
            if let retryMilliseconds { value["retry_ms"] = .number(retryMilliseconds) }
            for listener in widgetHealthListeners.values where listener.mountID == nil || listener.mountID == mountID {
                listener.callback(.object(value))
            }
        default:
            break
        }
        // The client handled the event first: a scene made its mount ready, a failure failed it,
        // a lost supervisor disconnected every mount, a refused save marked the app's drawn views and
        // a reset scene took that mark away.
        publishStatuses()
    }

    /// Sends each mount's status and refused save that changed since its page last heard them.
    private func publishStatuses() {
        for (mountID, mount) in mounts {
            publishStatus(mountID, mount.model.status)
            publishReloadFailure(mountID, mount.model.reloadFailure)
        }
    }

    /// Sends `mountID`'s refused save (`reason`), or its clearing (nil), once per change.
    private func publishReloadFailure(_ mountID: String, _ reason: String?) {
        guard mounts[mountID] != nil, reloadFailures[mountID] != reason else { return }
        reloadFailures[mountID] = reason
        let listeners = sceneListeners.values.filter { $0.mountID == nil || $0.mountID == mountID }
        // No subscriber yet: the page hears the refused save current when it subscribes.
        guard !listeners.isEmpty else { return }
        let data = reloadFailureJSON(mountID: mountID, reason: reason)
        for listener in listeners { listener.callback(data) }
    }

    private func publishStatus(_ mountID: String, _ status: AppSceneModel.Status) {
        guard mounts[mountID] != nil, statuses[mountID] != status else { return }
        statuses[mountID] = status
        if status == .ready { needsSlice(mountID: mountID) }
        let listeners = sceneListeners.values.filter { $0.mountID == nil || $0.mountID == mountID }
        // No subscriber yet: the page hears the status current when it subscribes.
        guard !listeners.isEmpty else { return }
        let data = statusJSON(mountID: mountID, status: status)
        for listener in listeners { listener.callback(data) }
    }

    /// Follows `mount`'s status and refused save for changes no supervisor event carries (a refused
    /// mount call, a reload that shows loading and drops the mark), for as long as the mount lives here.
    private func follow(_ mount: AppMount) {
        let model = mount.model
        let mountID = mount.id
        // task-owner: one watch per mount, cancelled when the page unmounts it or closes.
        statusWatches[mountID] = Task { [weak self] in
            for await state in ObservationStream({ MountState(status: model.status, reloadFailure: model.reloadFailure) }) {
                self?.publishStatus(mountID, state.status)
                self?.publishReloadFailure(mountID, state.reloadFailure)
            }
        }
    }

    // MARK: Bundle images

    /// `__appbundle/<mount_id>/<path>`: an image file inside that mount's app bundle, for this
    /// page's own mounts only. Each component is decoded once and must be a plain name (no `.`,
    /// `..`, separator or empty part), and the resolved file, symlinks followed, must stay inside the
    /// bundle; only image types are served, up to ``bundleImageLimit``. Anything else is a 404.
    /// `__appsymbol/<name>.png` is SF Symbol `name` as a black template PNG (``AppSceneSymbolImages``).
    public func resource(for request: PageResourceRequest) async -> PageResource? {
        if request.prefix == Self.symbolPrefix {
            guard request.path.count == 1, let file = request.path.first, file.hasSuffix(".png"),
                  let name = String(file.dropLast(4)).removingPercentEncoding,
                  let data = symbols.png(name) else { return nil }
            return PageResource(data: data, mimeType: "image/png")
        }
        guard request.prefix == Self.bundlePrefix, request.path.count >= 2,
              let mount = mounts[request.path[0]], let directory = mount.bundleDirectory,
              let file = Self.bundleFile(directory: directory, components: request.path.dropFirst()),
              let type = UTType(filenameExtension: file.pathExtension), type.conforms(to: .image),
              let data = await Self.read(file) else { return nil }
        return PageResource(data: data, mimeType: type.preferredMIMEType)
    }

    /// The file `components` name inside `directory`, or nil when one is not a plain name or the
    /// resolved path leaves the directory.
    nonisolated static func bundleFile(directory: URL, components: ArraySlice<String>) -> URL? {
        var names: [String] = []
        for component in components {
            guard let name = component.removingPercentEncoding, !name.isEmpty, name != ".", name != "..",
                  !name.contains("/"), !name.contains("\\"), !name.contains("\0") else { return nil }
            names.append(name)
        }
        guard !names.isEmpty else { return nil }
        let root = directory.standardizedFileURL.resolvingSymlinksInPath()
        let file = names.reduce(root) { $0.appending(path: $1, directoryHint: .notDirectory) }.standardizedFileURL.resolvingSymlinksInPath()
        let base = root.path.hasSuffix("/") ? root.path : root.path + "/"
        return file.path.hasPrefix(base) ? file : nil
    }

    @concurrent nonisolated private static func read(_ file: URL) async -> Data? {
        guard let size = try? file.blockingResourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
              size.isRegularFile == true, (size.fileSize ?? 0) <= bundleImageLimit else { return nil }
        return try? Data(blockingContentsOf: file, options: .mappedIfSafe)
    }
}

// The page speaks JSONValue, the apps client AppJSON: the same JSON, converted at this edge.

private func panelJSON(_ panel: AppSessionInfoPanel) -> JSONValue {
    var value: [String: JSONValue] = ["app": .string(panel.app), "section": .string(panel.section), "title": .string(panel.title)]
    if let symbol = panel.symbol { value["symbol"] = .string(symbol) }
    if let maxRows = panel.maxRows { value["maxRows"] = .number(Double(maxRows)) }
    return .object(value)
}

/// `{mount_id, revision, ops, reset?}`: one ops batch, `revision` the mount's scene revision it makes.
private func sceneJSON(mountID: String, revision: Int, ops: [AppSceneOp], reset: Bool) -> JSONValue {
    var value: [String: JSONValue] = ["mount_id": .string(mountID), "revision": .number(Double(revision)),
                                      "ops": .array(ops.map { pageJSON($0.json) })]
    if reset { value["reset"] = .bool(true) }
    return .object(value)
}

/// `{mount_id, status, reason?}`: the host model's status, the failure's raw reason or the disconnected line.
private func statusJSON(mountID: String, status: AppSceneModel.Status) -> JSONValue {
    var value: [String: JSONValue] = ["mount_id": .string(mountID)]
    switch status {
    case .loading: value["status"] = .string("loading")
    case .ready: value["status"] = .string("ready")
    case let .failed(reason):
        value["status"] = .string("failed")
        value["reason"] = .string(reason)
    case let .disconnected(reason):
        value["status"] = .string("disconnected")
        value["reason"] = .string(reason)
    }
    return .object(value)
}

/// `{mount_id, reload_failure: {reason}|null}`: the kept view's refused save, or none.
private func reloadFailureJSON(mountID: String, reason: String?) -> JSONValue {
    .object(["mount_id": .string(mountID), "reload_failure": reason.map { .object(["reason": .string($0)]) } ?? .null])
}

/// What ``AppsPanelsPageProvider`` follows of a mount's model.
private struct MountState: Equatable, Sendable {
    let status: AppSceneModel.Status
    let reloadFailure: String?
}

private func pageJSON(_ value: AppJSON) -> JSONValue {
    switch value {
    case .null: .null
    case let .bool(value): .bool(value)
    case let .number(value): .number(value)
    case let .string(value): .string(value)
    case let .array(values): .array(values.map(pageJSON))
    case let .object(values): .object(values.mapValues(pageJSON))
    }
}

private func appJSON(_ value: JSONValue) -> AppJSON {
    switch value {
    case .null: .null
    case let .bool(value): .bool(value)
    case let .number(value): .number(value)
    case let .string(value): .string(value)
    case let .array(values): .array(values.map(appJSON))
    case let .object(values): .object(values.mapValues(appJSON))
    }
}
