@testable import CmuxNextApp
import CmuxNextControl
import CmuxNextDaemon
import CmuxNextPages
@testable import CmuxNextRemoteLayerPane
import CmuxNextSettings
import CmuxRemoteLayerWire
import Foundation
import Testing

/// Settings > Helper Apps > Remove, from the card's request to the files: the page's part, the control router, the
/// panes and a daemon, with two helpers that saved values and files. Keep leaves everything on disk, for the day the
/// helper is added again; Delete takes that helper's alone.
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct RemoteLayerHelperRemoveTests {
    private typealias Scope = RemoteLayerStorageScope
    private nonisolated static let tab = "tab_0000000000000000000000000000000a"

    private final class NoActions: ControlActionExecutor {
        func performAction(_ request: ControlActionRequest) -> ControlActionOutcome { .ran }
    }

    private static func signer(_ name: String) -> RemoteLayerHelperSigner {
        .init(identifier: "dev.\(name)", teamID: nil, cdhash: name, path: "/Applications/\(name).app")
    }

    @Test func removeKeepsOrDeletesOnDiskWhatThePersonChose() async throws {
        try await PasswordManagerRouteTests.withApp(installKey: .generate()) { services, _ in
            let backend = RemoteLayerStorageBackend.daemon(link: services.daemon.cloudAPILink)
            let panes = RemoteLayerPanes(approvals: RemoteLayerHelperApprovals(storage: .memory()))
            panes.storageBackend = backend
            let router = ControlRouter(identity: ControlIdentity(version: "test", build: "1", bundleID: nil, tag: nil, processID: 0),
                                       executor: NoActions(), configuration: .init(requestDeadline: .seconds(30)))
            router.register(RemoteLayerControlMethods.make(panes, appBundle: URL(filePath: "/none"), caller: { _ in nil }, open: { _, _ in [:] }))
            let settings = SettingsHelperApps(host: .init { method, params in
                switch await router.handle(ControlRequest(method: method, params: params)) {
                case .success(let value): .value(value)
                case .failure(let error): .refused(error.message)
                }
            }, personOnly: "only a person")
            @MainActor func remove(_ helper: RemoteLayerAddedHelper, _ data: String) async throws -> JSONValue {
                try await settings.call(SettingsHelperApps.runOp, params: ["action": "remove", "id": .string(helper.id), "data": .string(data)],
                                        context: PageCallContext(page: PageDescriptor.settings.id, userGesture: true))
            }

            // Two helpers, each with a value and a file in one tab and in what its tabs share.
            let watch = await panes.approvals.add(Self.signer("watch"), name: "Watch")
            let other = await panes.approvals.add(Self.signer("other"), name: "Other")
            var files: [String: [URL]] = [:]
            for helper in [watch, other] {
                for tab in [Self.tab, nil] {
                    let scope = Scope(helper: RemoteLayerHelperStanding.daemonKey(helper.storageKey), tab: tab)
                    let folder = URL(filePath: try #require(try await backend.open(scope).directory))
                    try await backend.write(scope, ["owner": .string(helper.name)])
                    let file = folder.appending(path: "big")
                    try Data(helper.name.utf8).write(to: file)
                    files[helper.name, default: []].append(file)
                }
            }
            @MainActor func saved(_ helper: RemoteLayerAddedHelper) async throws -> [[String: RemoteLayerJSON]] {
                var values: [[String: RemoteLayerJSON]] = []
                for tab in [Self.tab, nil] {
                    values.append(try await backend.open(Scope(helper: RemoteLayerHelperStanding.daemonKey(helper.storageKey), tab: tab)).values)
                }
                return values
            }
            @MainActor func onDisk(_ helper: RemoteLayerAddedHelper) -> [String?] {
                files[helper.name, default: []].map { try? String(contentsOf: $0, encoding: .utf8) }
            }

            // Keep: out of the list, everything still there, and the helper added again has it.
            #expect(try await remove(watch, "keep") == .object([:]))
            #expect(await panes.approvals.all().map(\.name) == ["Other"])
            #expect(onDisk(watch) == ["Watch", "Watch"])
            let again = await panes.approvals.add(Self.signer("watch"), name: "Watch")
            #expect(try await saved(again) == [["owner": "Watch"], ["owner": "Watch"]])
            #expect(onDisk(again) == ["Watch", "Watch"])

            // Delete: its values and folder go, the other helper keeps both, and its place in the list.
            #expect(try await remove(again, "delete") == .object([:]))
            #expect(await panes.approvals.all().map(\.name) == ["Other"])
            let folder = try #require(files["Watch"]?.first).deletingLastPathComponent().deletingLastPathComponent()
            #expect(!FileManager.default.fileExists(atPath: folder.path), "\(folder.path) is still there")
            #expect(try await saved(again) == [[:], [:]])
            #expect(try await saved(other) == [["owner": "Other"], ["owner": "Other"]])
            #expect(onDisk(other) == ["Other", "Other"])
        }
    }
}
