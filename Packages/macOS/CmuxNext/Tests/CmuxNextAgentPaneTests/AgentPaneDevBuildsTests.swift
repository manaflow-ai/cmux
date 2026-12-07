@testable import CmuxNextAgentPane
import CmuxNextSettings
import Foundation
import Testing

/// Lawrence, 2026-12-06: the dev build card with its live percent in an agent chat, as in Home (#75670). The page
/// names the builds its cards show (`devBuild.watch {tags}`); the app watches them through the dev build opener and
/// pushes each change (`devBuilds`, `{tag: {status, button, progress?, busy, dot?}}`) to the pages that show it.
@MainActor
struct AgentPaneDevBuildsTests {
    let downloading = AgentPaneDevBuilds.Build(status: "Downloading 37% · 135.4 MB / 366 MB", button: "37%", progress: 0.37, busy: true)
    let ready = AgentPaneDevBuilds.Build(status: "pr-1-a · Opened", button: "Show", busy: false, dot: .ready)

    @Test func watchDecodesAndAMalformedOneIsRefused() {
        let tags = ["pr-75670-e306a79", "nightly-a1"]
        #expect(AgentPaneRequest(body: ["method": "devBuild.watch", "params": ["tags": tags]]) == .devBuildWatch(tags))
        #expect(AgentPaneRequest(body: ["method": "devBuild.watch", "params": ["tags": [String]()]]) == .devBuildWatch([]))
        let tooMany = (0...AgentPaneDevBuilds.maximumTags).map { "t\($0)" }
        for params: [String: Any] in [[:], ["tags": "pr-1-a"], ["tags": [3]], ["tags": [""]], ["tags": ["has space"]],
                                      ["tags": ["_cmux-hq"]], ["tags": [String(repeating: "x", count: 65)]], ["tags": tooMany],
                                      ["tags": ["a"], "extra": 1]] {
            #expect(AgentPaneRequest(body: ["method": "devBuild.watch", "params": params]) == .unsupported("devBuild.watch"), "\(params)")
        }
        #expect(AgentPageOps.all.contains(AgentPageOps.namespace + "devBuild.watch"))
    }

    @Test func theAppWatchesEveryPagesBuildsNewestFirstAndAtMostEight() {
        let hub = AgentPaneDevBuilds()
        var watched: [[String]] = []
        hub.onWatch = { watched.append($0) }
        let pages = (NSObject(), NSObject())
        let one = ObjectIdentifier(pages.0), two = ObjectIdentifier(pages.1)
        defer { withExtendedLifetime(pages) {} }
        _ = hub.watch(["a", "b"], page: one)
        _ = hub.watch(["c", "a"], page: two)
        #expect(watched.last == ["c", "a", "b"])
        _ = hub.watch(["a", "b"], page: one)
        #expect(watched.count == 2, "the same tags again change nothing")
        _ = hub.watch((0..<12).map { "n\($0)" }, page: two)
        #expect(watched.last == (0..<AgentPaneDevBuilds.maximumWatched).map { "n\($0)" })
        _ = hub.watch([], page: two)
        _ = hub.watch([], page: one)
        #expect(watched.last == [])
    }

    /// Review fix: a closed pane's cards stop their watch at once, not at the next page's watch.
    @Test func aClosedPagesBuildsAreNoLongerWatched() {
        let hub = AgentPaneDevBuilds()
        var watched: [[String]] = []
        hub.onWatch = { watched.append($0) }
        let pages = (NSObject(), NSObject())
        let one = ObjectIdentifier(pages.0), two = ObjectIdentifier(pages.1)
        defer { withExtendedLifetime(pages) {} }
        _ = hub.watch(["a"], page: one)
        _ = hub.watch(["b"], page: two)
        #expect(watched.last == ["b", "a"])
        hub.drop(page: two)
        #expect(watched.last == ["a"])
        hub.drop(page: two)
        #expect(watched.count == 3, "a second close changes nothing")
        hub.drop(page: one)
        #expect(watched.last == [])
    }

    @Test func aWatchIsAnsweredWithTheStateNowAndOnlyItsPagesHearAChange() {
        let hub = AgentPaneDevBuilds()
        hub.builds = ["pr-1-a": downloading, "other": ready]
        let pages = (NSObject(), NSObject())
        let one = ObjectIdentifier(pages.0), two = ObjectIdentifier(pages.1)
        defer { withExtendedLifetime(pages) {} }
        let reply = hub.watch(["pr-1-a", "gone"], page: one)
        #expect(JSONValue(foundation: reply) == ["builds": ["pr-1-a": downloading.json]])
        _ = hub.watch(["other"], page: two)
        let before = hub.builds
        hub.builds["pr-1-a"] = ready
        #expect(hub.pages(changedFrom: before) == [one])
        #expect(hub.value(for: one) == ["pr-1-a": ready.json])
        // A build the app stops reporting is sent as null, so the page clears it.
        let held = hub.builds
        hub.builds["pr-1-a"] = nil
        #expect(hub.pages(changedFrom: held) == [one])
        #expect(hub.value(for: one, changedFrom: held) == ["pr-1-a": .null])
    }

    @Test func aBuildIsSentAsThePageDrawsIt() {
        #expect(downloading.json == ["status": "Downloading 37% · 135.4 MB / 366 MB", "button": "37%", "progress": .number(0.37), "busy": .bool(true)])
        #expect(ready.json == ["status": "pr-1-a · Opened", "button": "Show", "busy": .bool(false), "dot": "ready"])
        #expect(AgentPageEvent.devBuilds(["pr-1-a": ready.json]).kind == "devBuilds")
    }
}
