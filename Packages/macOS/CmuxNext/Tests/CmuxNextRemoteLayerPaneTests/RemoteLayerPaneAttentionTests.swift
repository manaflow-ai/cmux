import AppKit
@testable import CmuxNextRemoteLayerPane
import CmuxRemoteLayerWire
import Testing

/// A helper's notifications and badge (PROTOCOL.md, "Notifications and badges"), cmux's side: the session keeps the
/// running helper's badge and hands its notifications to the app, except from a build in Preview; the panes add the
/// badges of a helper's tabs for its Settings row.
@MainActor @Suite(.serialized)
struct RemoteLayerPaneAttentionTests {
    typealias Fakes = RemoteLayerPaneSessionTests

    @Test func aBadgeMessageSetsTheTabsBadgeAndZeroClearsIt() async throws {
        let (session, helper, window) = try await Fakes.running(Fakes.StandInLauncher())
        defer { window.close() }
        var seen: [Int] = []
        session.onBadge = { seen.append($0) }
        #expect(session.badge == 0)
        helper.send(.badge(.init(count: 5)))
        try await Fakes.until { session.badge == 5 }
        #expect(session.report["badge"] as? Int == 5)
        helper.send(.badge(.init(count: 5)))  // the same count again changes nothing
        helper.send(.badge(.init(count: -3)))  // less than 0 is none
        try await Fakes.until { session.badge == 0 }
        #expect(seen == [5, 0])
    }

    @Test func theBadgeGoesWhenTheHelperEnds() async throws {
        let (session, helper, window) = try await Fakes.running(Fakes.StandInLauncher())
        defer { window.close() }
        helper.send(.badge(.init(count: 2)))
        try await Fakes.until { session.badge == 2 }
        helper.close()
        try await Fakes.until { session.badge == 0 }
    }

    @Test func aNotificationReachesTheApp_everyOneOfThem() async throws {
        let (session, helper, window) = try await Fakes.running(Fakes.StandInLauncher())
        defer { window.close() }
        var notes: [String] = []
        session.onNotify = { title, body in notes.append("\(title)|\(body)") }
        // No rate limit: an approved helper is the person's own app.
        for index in 1...20 { helper.send(.notify(.init(title: "Build \(index)", body: "done"))) }
        try await Fakes.until { notes.count == 20 }
        #expect(notes.first == "Build 1|done")
        #expect(notes.last == "Build 20|done")
    }

    @Test func aBuildInPreviewPostsNoNotification() async throws {
        let build = RemoteLayerHelperSigner(identifier: "stand-in", teamID: nil, cdhash: String(repeating: "b", count: 40), path: "/x")
        let (session, helper, window) = try await Fakes.running(Fakes.StandInLauncher(preview: build))
        defer { window.close() }
        #expect(session.preview != nil)
        var notes = 0
        session.onNotify = { _, _ in notes += 1 }
        helper.send(.notify(.init(title: "from preview")))
        // A badge still shows: it asks the person nothing and reaches nothing of theirs.
        helper.send(.badge(.init(count: 1)))
        try await Fakes.until { session.badge == 1 }
        #expect(notes == 0)
        // Once the person uses the build, its notifications are posted.
        session.usePreviewedBuild()
        helper.send(.notify(.init(title: "approved")))
        try await Fakes.until { notes == 1 }
    }

    /// Protocol 2: one helper process, two tabs. A badge or notification inside a tab's `surface.message` reaches that
    /// tab only; a bare notification goes on the first open tab; a bare badge has no tab and changes none.
    @Test func aVersion2HelpersBadgeAndNotificationReachTheirTab() async throws {
        let launcher = Fakes.StandInLauncher()
        let runtime = RemoteLayerHelperRuntime(source: Fakes.source, launcher: launcher)
        defer { runtime.stop() }
        var left: [RemoteLayerMessage] = []
        var right: [RemoteLayerMessage] = []
        let greeting = RemoteLayerMessage.hello(.init(geometry: .init(width: 320, height: 200, screenX: 0, screenY: 0, scale: 2),
                                                      appearance: .init(dark: false, background: "#ffffff", foreground: "#000000",
                                                                        accent: "#0a84ff"),
                                                      focused: false, active: true))
        let a = try await runtime.registerSurface(id: "left", onMessage: { if $0.type != "ready" { left.append($0) } }, onClose: { _ in })
        let b = try await runtime.registerSurface(id: "right", onMessage: { if $0.type != "ready" { right.append($0) } }, onClose: { _ in })
        a.channel.send(greeting)
        b.channel.send(greeting)
        let helper = try #require(launcher.helpers.first)
        try await Fakes.until { helper.messages.contains { $0.type == "hello" } }
        helper.send(.ready(.init(version: 2, pid: 0, name: "Watch")))
        try await Fakes.until { helper.messages.filter { $0.type == "surface.open" }.count == 2 }
        helper.send(.surface(id: "right", message: .badge(.init(count: 4))))
        helper.send(.surface(id: "left", message: .notify(.init(title: "Left", body: "done"))))
        helper.send(.badge(.init(count: 9)))
        helper.send(.notify(.init(title: "Process")))
        try await Fakes.until { left.count == 2 }
        #expect(right == [.badge(.init(count: 4))])
        #expect(left == [.notify(.init(title: "Left", body: "done")), .notify(.init(title: "Process"))])
    }

    @Test func aHelpersRowAddsTheBadgesOfItsTabs() {
        let badges = RemoteLayerPanes.badgesByPath([("/A.app/a", nil, 2), ("/B.app/b", nil, 0), ("/A.app/a", nil, 3), (nil, nil, 9)])
        #expect(badges == ["/A.app/a": 5])
    }

    /// One version 2 process shows its helper badge on every tab: Settings counts it once, not once per tab.
    @Test func tabsOfOneSharedProcessCountItsBadgeOnce() {
        let first = NSObject(), second = NSObject()
        let shared = ObjectIdentifier(first), other = ObjectIdentifier(second)
        let badges = RemoteLayerPanes.badgesByPath([("/A.app/a", shared, 3), ("/A.app/a", shared, 3), ("/A.app/a", shared, 1),
                                                     ("/A.app/a", other, 2), ("/A.app/a", nil, 4)])
        #expect(badges == ["/A.app/a": 9])
    }

    @Test func theOpenableRowsCarryTheirBadge() async throws {
        let bundle = URL(filePath: "/nonexistent-\(UUID().uuidString).app")
        let approvals = RemoteLayerHelperApprovals(storage: .memory())
        let rows = await RemoteLayerPanes.openable(approvals, appBundle: bundle, badges: [:])
        #expect(rows.isEmpty)
        let added = RemoteLayerHelperSigner(identifier: "dev.cmux.test.badge", teamID: nil, cdhash: String(repeating: "c", count: 40),
                                            path: "/Applications/Badge.app/Contents/MacOS/badge")
        _ = await approvals.add(added, name: "Badge")
        let counted = await RemoteLayerPanes.openable(approvals, appBundle: bundle, badges: [added.path: 4])
        #expect(counted.first?["badge"] as? Int == 4)
        let none = await RemoteLayerPanes.openable(approvals, appBundle: bundle, badges: [:])
        #expect(none.first?["badge"] as? Int == 0)
    }
}

/// A helper's notification as cmux posts it: its title, else its name; its name above its body.
@Suite struct RemoteLayerHelperNotificationTextTests {
    @Test func theNameLeadsTheBody() {
        let note = RemoteLayerPanes.notification(name: "Clock", title: "Timer done", body: "Tea is ready")
        #expect(note.title == "Timer done")
        #expect(note.body == "Clock\nTea is ready")
    }

    @Test func anEmptyTitleOrBodyFallsBackToTheName() {
        let note = RemoteLayerPanes.notification(name: "Clock", title: "  ", body: "\n")
        #expect(note.title == "Clock")
        #expect(note.body == "Clock")
    }
}
