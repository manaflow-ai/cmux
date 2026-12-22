import CmuxNextPages
import CmuxNextSettings
import Foundation
import Testing

/// Settings > Extensions > Helper Apps: the card lists what `remoteLayer.helpers.openable` answers (the sample helper
/// first, then the added ones), and its Open and Remove forward to `remoteLayer.open {helper}` and
/// `remoteLayer.helpers.remove {helper}`, only on the person's click in the Settings page.
@MainActor @Suite struct SettingsHelperAppsTests {
    static let settings = PageCallContext(page: PageDescriptor.settings.id, userGesture: true)
    static let rows: JSONValue = [
        ["id": "cmux.sample", "name": "Sample Helper", "path": "/Applications/cmux.app/Contents/Library/RemoteLayerSample/cmux-remote-layer-sample", "bundled": true],
        ["id": "TEAM.dev.clock", "name": "Clock", "path": "/Applications/Clock.app", "bundled": false],
    ]

    final class Calls { var made: [(String, [String: JSONValue])] = [] }

    static func part(_ calls: Calls = Calls(), answer: SettingsHelperApps.Reply? = .value(["helpers": rows])) -> SettingsHelperApps {
        SettingsHelperApps(host: .init(call: { method, params in
            calls.made.append((method, params))
            return answer
        }), personOnly: "only a person")
    }

    @Test func theListIsTheOpenableHelpersSampleFirst() async throws {
        let calls = Calls()
        let answer = try await Self.part(calls).call(SettingsHelperApps.listOp, params: .object([:]), context: Self.settings)
        #expect(calls.made.map(\.0) == ["remoteLayer.helpers.openable"])
        #expect(answer["available"] == .bool(true))
        let helpers = try #require(answer["helpers"]?.arrayValue)
        #expect(helpers.map { $0["id"] } == [.string("cmux.sample"), .string("TEAM.dev.clock")])
        #expect(helpers[0]["bundled"] == .bool(true))
    }

    /// Each row's badge (its tabs' counts, added) reaches the card as the openable list says it.
    @Test func eachRowCarriesItsBadge() async throws {
        let badged: JSONValue = [["id": "cmux.sample", "name": "Sample Helper", "path": "/s", "bundled": true, "badge": 4]]
        let answer = try await Self.part(answer: .value(["helpers": badged])).call(SettingsHelperApps.listOp, params: .object([:]),
                                                                                    context: Self.settings)
        let helpers = try #require(answer["helpers"]?.arrayValue)
        #expect(helpers[0]["badge"] == .number(4))
    }

    @Test func noRouterAnswersUnavailable() async throws {
        let answer = try await Self.part(answer: nil).call(SettingsHelperApps.listOp, params: .object([:]), context: Self.settings)
        #expect(answer["available"] == .bool(false))
    }

    @Test func openAndRemoveForwardTheHelperByID() async throws {
        let calls = Calls()
        let part = Self.part(calls, answer: .value(["tab": "t1"]))
        #expect(try await part.call(SettingsHelperApps.runOp, params: ["action": "open", "id": "cmux.sample"], context: Self.settings) == .object([:]))
        #expect(try await part.call(SettingsHelperApps.runOp, params: ["action": "remove", "id": "TEAM.dev.clock"], context: Self.settings) == .object([:]))
        #expect(calls.made.map(\.0) == ["remoteLayer.open", "remoteLayer.helpers.remove"])
        #expect(calls.made.map { $0.1["helper"] } == [.string("cmux.sample"), .string("TEAM.dev.clock")])
    }

    /// Remove deletes what the helper saved only when the person chose that; otherwise it says nothing of data.
    @Test func removeDeletesDataOnlyWhenChosen() async throws {
        let calls = Calls()
        let part = Self.part(calls, answer: .value(["removed": ["id": "TEAM.dev.clock"]]))
        for data in ["keep", "delete"] {
            _ = try await part.call(SettingsHelperApps.runOp, params: ["action": "remove", "id": "TEAM.dev.clock", "data": .string(data)], context: Self.settings)
        }
        #expect(calls.made.map(\.1) == [["helper": "TEAM.dev.clock"], ["helper": "TEAM.dev.clock", "data": "delete", "origin": "user"]])
    }

    /// The control method answers its own failures as a value with `error`: the row shows it.
    @Test func aFailureInTheReplyIsTheRowsError() async throws {
        let part = Self.part(answer: .value(["error": "Clock was removed, but not what it saved", "code": "storage_failed"]))
        let answer = try await part.call(SettingsHelperApps.runOp, params: ["action": "remove", "id": "TEAM.dev.clock", "data": "delete"], context: Self.settings)
        #expect(answer["error"] == .string("Clock was removed, but not what it saved"))
    }

    @Test func aRefusalComesBackAsTheRowsError() async throws {
        let part = Self.part(answer: .refused("the person declined to show /Applications/Clock.app this time"))
        let answer = try await part.call(SettingsHelperApps.runOp, params: ["action": "open", "id": "TEAM.dev.clock"], context: Self.settings)
        #expect(answer["error"] == .string("the person declined to show /Applications/Clock.app this time"))
    }

    /// The sample comes with cmux: Remove of it runs nothing.
    @Test func theSampleIsNotRemoved() async {
        let calls = Calls()
        await #expect(throws: PageError.self) {
            try await Self.part(calls).call(SettingsHelperApps.runOp, params: ["action": "remove", "id": "cmux.sample"], context: Self.settings)
        }
        #expect(calls.made.isEmpty)
    }

    /// A script (another page's, or Settings' own without a click) opens and removes nothing.
    @Test func onlyThePersonsClickInSettingsRuns() async {
        let calls = Calls()
        let part = Self.part(calls)
        for context in [PageCallContext(page: PageDescriptor.settings.id, userGesture: false),
                        PageCallContext(page: "cmux.other", userGesture: true)] {
            await #expect(throws: PageError.self) {
                try await part.call(SettingsHelperApps.runOp, params: ["action": "open", "id": "cmux.sample"], context: context)
            }
        }
        #expect(calls.made.isEmpty)
    }

    /// Show Helpers Folder: the router makes and names the folder, the page shows it in Finder, on a click only.
    @Test func showHelpersFolderRevealsTheFolderTheRouterNames() async throws {
        let calls = Calls()
        final class Revealed { var urls: [URL] = [] }
        let revealed = Revealed()
        let part = SettingsHelperApps(host: .init(call: { method, params in
            calls.made.append((method, params))
            return .value(["path": "/Users/x/Library/Application Support/cmux-next/helpers"])
        }, reveal: { revealed.urls.append($0) }), personOnly: "only a person")
        let answer = try await part.call(SettingsHelperApps.runOp, params: ["action": "folder"], context: Self.settings)
        #expect(calls.made.map(\.0) == ["remoteLayer.helpers.folder"])
        #expect(answer["path"] == .string("/Users/x/Library/Application Support/cmux-next/helpers"))
        #expect(revealed.urls.map(\.path) == ["/Users/x/Library/Application Support/cmux-next/helpers"])
        await #expect(throws: PageError.self) {
            try await part.call(SettingsHelperApps.runOp, params: ["action": "folder"], context: PageCallContext(page: PageDescriptor.settings.id, userGesture: false))
        }
        #expect(revealed.urls.count == 1)
    }
}
