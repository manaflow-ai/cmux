import Foundation
import Testing
@testable import CmuxMobileLive
import CmuxMobileSurfaces

/// The push registration carries the Live Activity tokens (PROTOCOL.md "Live Activities", API 0.22.0).
@Suite(.timeLimit(.minutes(1)))
@MainActor
struct LiveActivityRegistrationTests {
    private let mac = "4f1c2a8e-0b6d-4e57-9a3c-2d7e8f9a0b1c"

    @Test func bodyCarriesTheTokensInTheServiceShape() throws {
        let tokens = LiveActivityTokens(pushToStart: "ab01", activities: [mac: "cd02"])
        let body = LiveAPI.pushBody(token: "ff", environment: "sandbox", topic: "dev.cmux.app.internal", kinds: ["question"],
                                    mutedMacs: [], previews: true, liveActivities: tokens)
        let json = try #require(try JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject: body)) as? [String: Any])
        let live = try #require(json["liveActivities"] as? [String: Any])
        #expect(live["pushToStart"] as? String == "ab01")
        #expect(live["activities"] as? [String: String] == [mac: "cd02"])
        #expect(json["token"] as? String == "ff")
        #expect(json["previews"] as? Bool == true)
    }

    /// An empty set is sent as one (the service forgets ended activities); no start token leaves the key out;
    /// nil leaves out the whole field (the service keeps what it has).
    @Test func emptyAndMissingTokens() throws {
        func encoded(_ tokens: LiveActivityTokens?) throws -> [String: Any] {
            let body = LiveAPI.pushBody(token: "ff", environment: "production", topic: "com.cmux.app", kinds: [],
                                        mutedMacs: [], previews: false, liveActivities: tokens)
            return try #require(try JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject: body)) as? [String: Any])
        }
        let empty = try #require(try encoded(LiveActivityTokens())["liveActivities"] as? [String: Any])
        #expect(empty["pushToStart"] == nil)
        #expect((empty["activities"] as? [String: String])?.isEmpty == true)
        #expect(try encoded(nil)["liveActivities"] == nil)
    }

    @Test func keyIgnoresDictionaryOrder() {
        let a = LiveActivityTokens(pushToStart: nil, activities: ["a": "1", "b": "2", "c": "3"])
        var b = LiveActivityTokens(pushToStart: nil, activities: [:])
        for (k, v) in [("c", "3"), ("a", "1"), ("b", "2")] { b.activities[k] = v }
        #expect(PushRegistration.Registration.key(a) == PushRegistration.Registration.key(b))
        #expect(PushRegistration.Registration.key(a) != PushRegistration.Registration.key(LiveActivityTokens(pushToStart: "x", activities: a.activities)))
    }

    /// A board change re-sends the registration with the new set; the same set again sends nothing.
    @Test func boardChangesResendOnlyNewSets() async {
        let board = LiveActivityTokenBoard()
        let server = TokenServer()
        let registration = PushRegistration(topic: "test.cmux.push", board: board,
                                            register: { server.puts.append($0.liveActivities) },
                                            delete: { _, _ in })
        registration.attach(api: LiveAPI(baseURL: URL(fileURLWithPath: "/unused"), accessToken: { _ in "unused" }), deviceID: "phone")
        registration.setPreferences(.init(kinds: ["question"]))
        registration.didRegister(deviceToken: Data([1, 2]))
        await registration.task?.value
        #expect(server.puts == [LiveActivityTokens()])

        board.setActivity(macID: mac, token: Data([0xab, 0xcd]))
        while server.puts.count < 2 { await Task.yield() }
        await registration.task?.value
        #expect(server.puts.last == LiveActivityTokens(activities: [mac: "abcd"]))

        // The same set again (a token ActivityKit hands out twice) sends nothing.
        registration.setLiveActivities(LiveActivityTokens(activities: [mac: "abcd"]))
        await registration.task?.value
        #expect(server.puts.count == 2)

        board.removeActivity(macID: mac)
        while server.puts.count < 3 { await Task.yield() }
        #expect(server.puts.last == LiveActivityTokens())
    }
}

@MainActor
private final class TokenServer {
    var puts: [LiveActivityTokens] = []
}
