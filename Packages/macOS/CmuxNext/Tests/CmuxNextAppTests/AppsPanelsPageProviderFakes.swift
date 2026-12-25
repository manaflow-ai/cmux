import AppKit
import CmuxNextAgentPane
@testable import CmuxNextApps
import CmuxNextPages
import CmuxNextSettings
import Foundation
@testable import CmuxNextApp

@MainActor
final class PanelsHeard {
    var events: [JSONValue] = []
}

@MainActor
final class FakePanelsTransport: AppsTransport {
    var availability: AppsAvailability = .available(epoch: 1)
    private let manifest: AppJSON
    private let bundleDirectory: String?

    /// The listed app is hidden (Settings > Apps > Hide): it shows on no surface.
    var hidden = false
    /// The daemon lists the app; false: it has not loaded it yet.
    var listed = true
    private var listRevision: UInt64 = 0

    init(manifest: AppJSON = FakePanelsTransport.sessionInfo, bundleDirectory: String? = nil) {
        self.manifest = manifest
        self.bundleDirectory = bundleDirectory
    }
    var onEvent: ((AppsTransportEvent) -> Void)?
    var mounts: [(interface: String, context: AppJSON)] = []
    var unmounts: [String] = []
    var dispatches: [String] = []
    var storeCalls: [(op: String, args: AppJSON, origin: AppOrigin)] = []
    /// The mounts `apps.widgets.meters` reports (the daemon counts every page of the connection).
    var meterMounts: [String] = []

    /// One implementation of each surface's interface, by the user's own app.
    static func everySurface(id: String = "local/customize") -> AppJSON { [
        "id": .string(id), "version": "1.0.0", "manifestVersion": 2, "publisher": ["name": "local"],
        "implements": [
            "cmux.pane/1": ["export": "renderPane"],
            "cmux.section/1": ["export": "renderSection"],
            "cmux.hovercard/1": ["export": "renderCard"],
            "cmux.session.info.section/1": ["export": "renderInfo"],
            "cmux.chat.widget/1": ["export": "renderWidget"],
            "cmux.newtab/1": ["export": "renderNewTab"],
            "cmux.widget/1": ["export": "renderWidget", "options": ["sizes": ["small", "medium"]]],
        ],
    ] }

    static let sessionInfo: AppJSON = [
        "id": "local/customize", "version": "1.0.0", "publisher": ["name": "local"],
        "contributes": ["sessionInfoSections": [["id": "prs", "title": "PRs", "render": "renderPRs"]]],
    ]

    func start() {}
    func list() async throws(AppsTransportError) -> AppsListReply {
        var record: [String: AppJSON] = ["id": manifest["id"] ?? "local/customize", "installed": true, "hidden": .bool(hidden), "manifest": manifest]
        if let bundleDirectory { record["bundle_dir"] = .string(bundleDirectory) }
        listRevision += 1
        return AppsListReply(revision: listRevision, apps: listed ? [AppRecord(json: .object(record))].compactMap { $0 } : [])
    }
    func sessionInfoPanels() async throws(AppsTransportError) -> [AppSessionInfoPanel] {
        [AppSessionInfoPanel(json: ["app": "local/customize", "section": "prs", "title": "PRs"])].compactMap { $0 }
    }
    func composerPlaces() async throws(AppsTransportError) -> AppJSON {
        ["commands": [["app": "local/standup", "extension": "Standup", "name": "standup",
                       "description": "Ask for today's standup", "insert": "Write my standup notes."]],
         "mentions": []]
    }
    var mentionQueries: [AppJSON] = []
    func composerMentions(_ args: AppJSON) async throws(AppsTransportError) -> AppJSON {
        mentionQueries.append(args)
        return ["mentions": [["app": "local/team-flow", "extension": "Team flow", "prefix": "pr", "id": "44139",
                              "label": "#44139 Screen sharing", "insert": "PR #44139"]]]
    }
    func set(app: String, change: AppChange, origin: AppOrigin, idempotencyKey: String) async throws(AppsTransportError) -> AppRecord {
        throw AppsTransportError(message: "unused")
    }
    func mount(app: String, interface: String, mountID: String, context: AppJSON) async throws(AppsTransportError) {
        mounts.append((interface, context))
    }
    func unmount(mountID: String) async throws(AppsTransportError) { unmounts.append(mountID) }
    func dispatch(mountID: String, node: String, event: String, payload: AppJSON) async throws(AppsTransportError) {
        dispatches.append("\(mountID) \(node) \(event)")
    }
    func run(app: String, op: String, args: AppJSON, origin: AppOrigin, idempotencyKey: String) async throws(AppsTransportError) -> AppJSON {
        .null
    }
    func logs(app: String, follow: Bool) async throws(AppsTransportError) -> [AppLogLine] { [] }
    var routes: [AppJSON] = []
    func chatWidgetRoute(_ args: AppJSON) async throws(AppsTransportError) -> AppJSON {
        routes.append(args)
        return ["widget": ["app": "local/customize", "interface": "cmux.chat.widget/1", "title": "Card",
                           "context": ["surface": "chatWidget", "widget": ["key": "tool:t1"]]]]
    }
    func storeCall(_ op: String, args: AppJSON, origin: AppOrigin) async throws(AppsTransportError) -> AppJSON {
        storeCalls.append((op, args, origin))
        switch op {
        case "apps.widgets.list": return ["widgets": [], "layout": ["revision": 3, "newtab": []]]
        case "apps.widgets.meters": return ["meters": .array(meterMounts.map { id -> AppJSON in ["mount_id": .string(id), "ticks": 1] })]
        default: return [:]
        }
    }
}
