public import AppKit
public import CmuxNextPages
public import CmuxNextSettings
import Foundation
import CmuxNextCompat
import UniformTypeIdentifiers

extension AppsPanelsPageProvider {
    // MARK: Widgets

    /// `widgets.list {place?}`: the widgets the person can place and the layout, as the daemon answers.
    func widgetsList(_ params: JSONValue) async throws -> JSONValue {
        var args: [String: AppJSON] = [:]
        if let place = params["place"] {
            guard let name = place.stringValue else { throw PageError.invalidParams("place is newtab or sidebar") }
            args["place"] = .string(name)
        }
        return try await widgetCall("apps.widgets.list", args: .object(args), origin: .script)
    }

    /// `widgets.layout.edit {place, edit, idempotency_key}`: the person's one edit (add, remove, resize,
    /// move, configure); the daemon checks it against the widget, saves it and tells every page.
    func widgetsEdit(_ params: JSONValue) async throws -> JSONValue {
        guard let place = params["place"]?.stringValue, let edit = params["edit"], case .object = edit,
              let key = params["idempotency_key"]?.stringValue, !key.isEmpty else {
            throw PageError.invalidParams("place, an edit object and an idempotency_key are required")
        }
        let args: AppJSON = ["place": .string(place), "edit": appJSON(edit), "idempotency_key": .string(key)]
        return try await widgetCall("apps.widgets.layout.edit", args: args, origin: .user)
    }

    /// `widgets.visible {mount_id, visible}`: one of this page's widget tiles scrolled in or out, or
    /// the page was shown or hidden. Sent after the mount, on the client's mount chain.
    func widgetVisible(_ params: JSONValue) throws -> JSONValue {
        guard let mountID = params["mount_id"]?.stringValue, let visible = params["visible"]?.boolValue else {
            throw PageError.invalidParams("mount_id and visible are required")
        }
        guard let mount = mounts[mountID] else { throw PageError(code: "cmux.apps.panels.not_found", message: "No such mount") }
        client.setWidgetVisible(mount, visible)
        return .object([:])
    }

    /// `widgets.meters {}`: this page's widget mounts with their refresh interval, ticks and held
    /// batches (the edit mode's meter). The daemon counts per connection; the page sees its own.
    func widgetMeters() async throws -> JSONValue {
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

    func handle(_ event: AppsTransportEvent) {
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
        // a lost supervisor disconnected every mount.
        publishStatuses()
    }

    /// Sends each mount's status that changed since its page last heard it.
    func publishStatuses() {
        for (mountID, mount) in mounts { publishStatus(mountID, mount.model.status) }
    }

    func publishStatus(_ mountID: String, _ status: AppSceneModel.Status) {
        guard mounts[mountID] != nil, statuses[mountID] != status else { return }
        statuses[mountID] = status
        if status == .ready { needsSlice(mountID: mountID) }
        let listeners = sceneListeners.values.filter { $0.mountID == nil || $0.mountID == mountID }
        // No subscriber yet: the page hears the status current when it subscribes.
        guard !listeners.isEmpty else { return }
        let data = statusJSON(mountID: mountID, status: status)
        for listener in listeners { listener.callback(data) }
    }

    /// Follows `mount`'s status for changes no supervisor event carries (a refused mount call, a
    /// reload that shows loading), for as long as the mount lives here.
    func follow(_ mount: AppMount) {
        let model = mount.model
        let mountID = mount.id
        // task-owner: one watch per mount, cancelled when the page unmounts it or closes.
        statusWatches[mountID] = Task { [weak self] in
            for await status in ObservationStream({ model.status }) {
                self?.publishStatus(mountID, status)
            }
        }
    }

    // MARK: Bundle images

    /// `__appbundle/<mount_id>/<path>`: an image file inside that mount's app bundle, for this
    /// page's own mounts only. Each component is decoded once and must be a plain name (no `.`,
    /// `..`, separator or empty part), and the resolved file, symlinks followed, must stay inside the
    /// bundle; only image types are served, up to ``bundleImageLimit``. Anything else is a 404.
    public func resource(for request: PageResourceRequest) async -> PageResource? {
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

func panelJSON(_ panel: AppSessionInfoPanel) -> JSONValue {
    var value: [String: JSONValue] = ["app": .string(panel.app), "section": .string(panel.section), "title": .string(panel.title)]
    if let symbol = panel.symbol { value["symbol"] = .string(symbol) }
    if let maxRows = panel.maxRows { value["maxRows"] = .number(Double(maxRows)) }
    return .object(value)
}

/// `{mount_id, revision, ops, reset?}`: one ops batch, `revision` the mount's scene revision it makes.
func sceneJSON(mountID: String, revision: Int, ops: [AppSceneOp], reset: Bool) -> JSONValue {
    var value: [String: JSONValue] = ["mount_id": .string(mountID), "revision": .number(Double(revision)),
                                      "ops": .array(ops.map { pageJSON($0.json) })]
    if reset { value["reset"] = .bool(true) }
    return .object(value)
}

/// `{mount_id, status, reason?}`: the host model's status, the failure's raw reason or the disconnected line.
func statusJSON(mountID: String, status: AppSceneModel.Status) -> JSONValue {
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

func pageJSON(_ value: AppJSON) -> JSONValue {
    switch value {
    case .null: .null
    case let .bool(value): .bool(value)
    case let .number(value): .number(value)
    case let .string(value): .string(value)
    case let .array(values): .array(values.map(pageJSON))
    case let .object(values): .object(values.mapValues(pageJSON))
    }
}

func appJSON(_ value: JSONValue) -> AppJSON {
    switch value {
    case .null: .null
    case let .bool(value): .bool(value)
    case let .number(value): .number(value)
    case let .string(value): .string(value)
    case let .array(values): .array(values.map(appJSON))
    case let .object(values): .object(values.mapValues(appJSON))
    }
}
