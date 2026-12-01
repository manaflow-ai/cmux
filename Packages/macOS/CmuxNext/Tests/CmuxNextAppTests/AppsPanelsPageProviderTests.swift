import AppKit
import CmuxNextAgentPane
@testable import CmuxNextApps
import CmuxNextPages
import CmuxNextSettings
import Foundation
import Testing
@testable import CmuxNextApp

/// Session Info app sections on the agent page: `cmux.apps.panels.*` forwards to the app
/// supervisor, and a closed page ends its mounts.
@MainActor @Suite struct AppsPanelsPageProviderTests {
    private static let page = PageCallContext(page: PageDescriptor.agent.id)
    private static let click = PageCallContext(page: PageDescriptor.agent.id, userGesture: true, gestureEvent: 1)

    @Test func onlyTheAgentAndStorePagesAdmitPanels() {
        #expect(PageDescriptor.agent.admits("cmux.apps.panels.mount"))
        #expect(!PageDescriptor.agent.admits("cmux.apps.install"), "the agent page gets the panel ops only")
        #expect(PageDescriptor.apps.admits("cmux.apps.panels.list"))
        #expect(!PageDescriptor.settings.admits("cmux.apps.panels.list"))
    }

    /// The composer's extension commands are the daemon's answer, passed through as it is.
    @Test func forwardsTheComposerPlacesAsTheDaemonAnswersThem() async throws {
        let transport = FakePanelsTransport()
        let client = AppsClient(transport: transport)
        client.start()
        for _ in 0..<100 where !client.hasList { await Task.yield() }
        let provider = AppsPanelsPageProvider(client: client)
        #expect(PageDescriptor.agent.admits("cmux.apps.panels.composer"))
        let listed = try await provider.call("cmux.apps.panels.composer", params: .object([:]), context: Self.page)
        let command = listed["commands"]?.arrayValue?.first
        #expect(command?["name"]?.stringValue == "standup")
        #expect(command?["insert"]?.stringValue == "Write my standup notes.")
        #expect(command?["extension"]?.stringValue == "Standup")
    }

    /// An `@` word asks the daemon for the extension items that match it; the page gets them as they are.
    @Test func forwardsTheComposerMentionsQueryAndAnswer() async throws {
        let transport = FakePanelsTransport()
        let client = AppsClient(transport: transport)
        client.start()
        for _ in 0..<100 where !client.hasList { await Task.yield() }
        let provider = AppsPanelsPageProvider(client: client)
        #expect(PageDescriptor.agent.admits("cmux.apps.panels.mentions"))
        let found = try await provider.call("cmux.apps.panels.mentions",
                                            params: .object(["query": "441", "prefix": "pr"]), context: Self.page)
        #expect(transport.mentionQueries.first?["query"]?.stringValue == "441")
        #expect(transport.mentionQueries.first?["prefix"]?.stringValue == "pr")
        let mention = found["mentions"]?.arrayValue?.first
        #expect(mention?["label"]?.stringValue == "#44139 Screen sharing")
        #expect(mention?["insert"]?.stringValue == "PR #44139")
        await #expect(throws: PageError.self) {
            try await provider.call("cmux.apps.panels.mentions", params: .object([:]), context: Self.page)
        }
    }

    @Test func forwardsListMountSceneDispatchAndUnmountsOnClose() async throws {
        let transport = FakePanelsTransport()
        let client = AppsClient(transport: transport)
        client.start()
        for _ in 0..<100 where !client.hasList { await Task.yield() }
        try #require(client.hasList)
        let provider = AppsPanelsPageProvider(client: client)

        let listed = try await provider.call("cmux.apps.panels.list", params: .object([:]), context: Self.page)
        #expect(listed["panels"]?.arrayValue?.first?["app"]?.stringValue == "local/customize")
        #expect(listed["panels"]?.arrayValue?.first?["section"]?.stringValue == "prs")

        let mounted = try await provider.call("cmux.apps.panels.mount", params: .object([
            "surface": "sessionInfoSection", "app": "local/customize", "section": "prs",
            "context": .object(["session_id": "s1", "cwd": "/tmp/repo", "branch": "main"]),
        ]), context: Self.page)
        let mountID = try #require(mounted["mount_id"]?.stringValue)
        await client.tail?.value
        let sent = try #require(transport.mounts.first)
        #expect(sent.interface == "cmux.session.info.section/1")
        #expect(sent.context["session_id"]?.stringValue == "s1")
        #expect(sent.context["cwd"]?.stringValue == "/tmp/repo")
        #expect(sent.context["surface"]?.stringValue == "sessionInfoSection")

        // Ops that land before the page subscribes reach its first subscriber as a reset, then the
        // mount's current status.
        transport.onEvent?(.scene(mountID: mountID, ops: [.root(id: "n1")]))
        let box = Heard()
        let subscription = try await provider.subscribe("cmux.apps.panels.scene", filter: .object(["mount_id": .string(mountID)]),
                                                        context: Self.page) { box.events.append($0) }
        #expect(box.events.count == 2)
        #expect(box.events.first?["reset"]?.boolValue == true)
        #expect(box.events.first?["ops"]?.arrayValue?.first?["op"]?.stringValue == "root")
        #expect(box.events.last?["status"]?.stringValue == "loading")
        transport.onEvent?(.scene(mountID: mountID, ops: [.remove(id: "n1")]))
        #expect(box.events.count == 3)
        #expect(box.events.last?["reset"] == nil)
        #expect(box.events.last?["ops"] != nil)
        _ = subscription

        let dispatch: JSONValue = .object(["mount_id": .string(mountID), "node": "n1", "event": "tap"])
        await #expect(throws: PageError.self) {
            try await provider.call("cmux.apps.panels.dispatch", params: dispatch, context: Self.page)
        }
        _ = try await provider.call("cmux.apps.panels.dispatch", params: dispatch, context: Self.click)
        await client.tail?.value
        #expect(transport.dispatches == ["\(mountID) n1 tap"])

        let router = PageRouter(descriptor: .agent, routes: [PageRoute(prefix: AppsPanelsPageProvider.namespace, provider: provider)])
        router.close()
        await client.tail?.value
        #expect(transport.unmounts == [mountID])
    }

    /// Each mount's scene batches carry its own revision, one more per batch from 1, resets and the first
    /// subscriber's replay included, statuses not; a mount's visible slice (surface = mount id) echoes it.
    @Test func sceneBatchesCountARevisionPerMountAndTheSliceEchoesIt() async throws {
        let transport = FakePanelsTransport()
        let client = try await Self.listedClient(transport)
        let provider = AppsPanelsPageProvider(client: client)
        let a = try #require(try await Self.mount(provider, surface: "sessionInfoSection", section: "prs")["mount_id"]?.stringValue)
        let b = try #require(try await Self.mount(provider, surface: "sessionInfoSection", section: "prs")["mount_id"]?.stringValue)
        #expect(provider.sceneRevision(mountID: a) == 0)

        // Two batches before the page subscribes reach it as one reset: revision 1.
        transport.onEvent?(.scene(mountID: a, ops: [.root(id: "n1")]))
        transport.onEvent?(.scene(mountID: a, ops: [.remove(id: "n1")]))
        let heard = Heard()
        let subscription = try await provider.subscribe("cmux.apps.panels.scene", filter: .object(["mount_id": .string(a)]),
                                                        context: Self.page) { heard.events.append($0) }
        defer { subscription.cancel() }
        let batches = { heard.events.filter { $0["ops"] != nil } }
        #expect(batches().map { $0["revision"]?.intValue } == [1])
        #expect(heard.events.filter { $0["status"] != nil }.allSatisfy { $0["revision"] == nil }, "a status carries no revision")

        transport.onEvent?(.scene(mountID: a, ops: [.root(id: "n2")]))
        transport.onEvent?(.scene(mountID: a, ops: [.root(id: "n3")], reset: true))
        #expect(batches().map { $0["revision"]?.intValue } == [1, 2, 3])
        #expect(provider.sceneRevision(mountID: a) == 3)
        // Another mount counts its own.
        let other = try await provider.subscribe("cmux.apps.panels.scene", filter: .object(["mount_id": .string(b)]),
                                                 context: Self.page) { _ in }
        defer { other.cancel() }
        transport.onEvent?(.scene(mountID: b, ops: [.root(id: "m1")]))
        #expect(provider.sceneRevision(mountID: b) == 1)
        #expect(provider.sceneRevision(mountID: a) == 3)

        // The mount's slice is measured against its scene's revision.
        let slices = PageVisibleSlices()
        let tracker = PageVisibleSliceTracker(surface: a, slices: slices, view: { nil },
                                              measure: { (CGRect(x: 0, y: 40, width: 300, height: 120.4), 600) },
                                              revision: { provider.sceneRevision(mountID: a) ?? 0 })
        var sliced: [JSONValue] = []
        let sliceSubscription = try await slices.subscribe(PageVisibleSlices.stream, filter: .object(["surface": .string(a)]),
                                                           context: Self.page) { sliced.append($0) }
        defer { sliceSubscription.cancel() }
        #expect(tracker.sendNow())
        #expect(!tracker.sendNow(), "nothing changed")
        #expect(sliced.last?["surface"]?.stringValue == a)
        #expect(sliced.last?["revision"]?.intValue == 3)
        #expect(sliced.last?["top"]?.intValue == 40)
        #expect(sliced.last?["height"]?.intValue == 120)
        transport.onEvent?(.scene(mountID: a, ops: [.root(id: "n4")]))
        #expect(tracker.sendNow())
        #expect(sliced.last?["revision"]?.intValue == 4)
        #expect(sliced.count == 2)
        // A surface hears only its own slices; a subscription names its surface.
        #expect(slices.push(.init(surface: b, revision: 1, top: 0, height: 10)))
        #expect(sliced.count == 2)
        await #expect(throws: PageError.self) {
            _ = try await slices.subscribe(PageVisibleSlices.stream, filter: .object([:]), context: Self.page) { _ in }
        }
    }

    /// Each mount has its own slice tracker (surface = mount id, revision = its scene revision) from mount to
    /// unmount: two mounts drawn by two views in one scrolling list each hear only their own part in sight.
    @Test func eachMountHearsOnlyItsOwnSlice() async throws {
        let transport = FakePanelsTransport()
        let client = try await Self.listedClient(transport)
        let provider = AppsPanelsPageProvider(client: client)
        #expect(PageDescriptor.agent.admits(PageVisibleSlices.stream))
        #expect(provider.routes.contains { $0.prefix == PageVisibleSlices.stream })
        let a = try #require(try await Self.mount(provider, surface: "sessionInfoSection", section: "prs")["mount_id"]?.stringValue)
        let b = try #require(try await Self.mount(provider, surface: "sessionInfoSection", section: "prs")["mount_id"]?.stringValue)
        // No view draws a mount yet (the page scrolls it itself): nothing is sent.
        #expect(!provider.sendSliceNow(mountID: a))

        // Two 600 pt mount views stacked in a 400 pt scrolling list.
        final class Flipped: NSView { override var isFlipped: Bool { true } }
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 300, height: 400))
        let document = Flipped(frame: NSRect(x: 0, y: 0, width: 300, height: 1_200))
        scroll.documentView = document
        let views = [a: Flipped(frame: NSRect(x: 0, y: 0, width: 300, height: 600)),
                     b: Flipped(frame: NSRect(x: 0, y: 600, width: 300, height: 600))]
        for view in views.values { document.addSubview(view) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = scroll
        window.orderFrontRegardless()
        defer { window.close() }
        provider.mountView = { views[$0] }

        var heard: [String: [JSONValue]] = [a: [], b: []]
        var subscriptions: [PageSubscription] = []
        for id in [a, b] {
            subscriptions.append(try await provider.slices.subscribe(PageVisibleSlices.stream, filter: .object(["surface": .string(id)]),
                                                                     context: Self.page) { heard[id, default: []].append($0) })
        }
        defer { for subscription in subscriptions { subscription.cancel() } }
        transport.onEvent?(.scene(mountID: a, ops: [.root(id: "n1")]))
        #expect(provider.sendSliceNow(mountID: a))
        #expect(provider.sendSliceNow(mountID: b))
        #expect(heard[a]?.count == 1)
        #expect(heard[b]?.count == 1)
        #expect(heard[a]?.last?["surface"]?.stringValue == a)
        #expect(heard[a]?.last?["revision"]?.intValue == provider.sceneRevision(mountID: a))
        #expect(heard[a]?.last?["top"]?.intValue == 0)
        #expect(heard[a]?.last?["height"]?.intValue == 400)
        #expect(heard[b]?.last?["surface"]?.stringValue == b)
        #expect(heard[b]?.last?["height"]?.intValue == 0, "b is below the list's bottom")

        // Scrolling 300 pt shows a's last 300 and b's first 100; each hears its own once more.
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 300))
        scroll.reflectScrolledClipView(scroll.contentView)
        #expect(provider.sendSliceNow(mountID: a))
        #expect(provider.sendSliceNow(mountID: b))
        #expect(!provider.sendSliceNow(mountID: a), "nothing changed")
        #expect(heard[a]?.count == 2)
        #expect(heard[b]?.count == 2)
        #expect(heard[a]?.last?["top"]?.intValue == 300)
        #expect(heard[a]?.last?["height"]?.intValue == 300)
        #expect(heard[b]?.last?["top"]?.intValue == 0)
        #expect(heard[b]?.last?["height"]?.intValue == 100)
        #expect(heard[b]?.allSatisfy { $0["surface"]?.stringValue == b } == true)

        // Unmounted, a mount sends no more.
        _ = try await provider.call("cmux.apps.panels.unmount", params: .object(["mount_id": .string(b)]), context: Self.page)
        #expect(!provider.sendSliceNow(mountID: b))
        #expect(provider.slices.slice(b) == nil)
    }

    /// A started client over `transport`, its list landed.
    private static func listedClient(_ transport: FakePanelsTransport) async throws -> AppsClient {
        let client = AppsClient(transport: transport)
        client.start()
        for _ in 0..<100 where !client.hasList { await Task.yield() }
        try #require(client.hasList)
        return client
    }

    private static func mount(_ provider: AppsPanelsPageProvider, surface: String, app: String = "local/customize",
                              section: String? = nil) async throws -> JSONValue {
        var params: [String: JSONValue] = ["surface": .string(surface), "app": .string(app), "context": .object(["session_id": "s1"])]
        if let section { params["section"] = .string(section) }
        return try await provider.call("cmux.apps.panels.mount", params: .object(params), context: Self.page)
    }

    @Test func mountResolvesEachSurfaceAsItsNativeHostDoes() async throws {
        let transport = FakePanelsTransport(manifest: FakePanelsTransport.everySurface())
        let client = try await Self.listedClient(transport)
        let provider = AppsPanelsPageProvider(client: client)

        for (surface, section, interface) in [
            ("pane", nil, "cmux.pane/1"),
            ("sidebarSection", "cmux.section/1", "cmux.section/1"),
            // A single scene section answers any id, as the sidebar resolves it.
            ("sidebarSection", "other", "cmux.section/1"),
            ("hoverCard", nil, "cmux.hovercard/1"),
            ("sessionInfoSection", "cmux.session.info.section/1", "cmux.session.info.section/1"),
            ("chatWidget", nil, "cmux.chat.widget/1"),
            // The whole New Tab page (tabs.newTabApp names the app; the page asks for no section).
            ("newTab", nil, "cmux.newtab/1"),
            // One New Tab widget tile (`cmux.widget/1`); the daemon checks its place, size and instance.
            ("widget", nil, "cmux.widget/1"),
        ] as [(String, String?, String)] {
            let reply = try await Self.mount(provider, surface: surface, section: section)
            #expect(reply["mount_id"]?.stringValue != nil)
            await client.tail?.value
            #expect(transport.mounts.last?.interface == interface)
            #expect(transport.mounts.last?.context["surface"]?.stringValue == surface)
        }

        // A surface the page does not name, a missing section and an unknown app are refused.
        await #expect(throws: PageError.self) { try await Self.mount(provider, surface: "statusItem") }
        await #expect(throws: PageError.self) {
            try await provider.call("cmux.apps.panels.mount", params: .object(["app": "local/customize", "context": .object([:])]), context: Self.page)
        }
        await #expect(throws: PageError.self) { try await Self.mount(provider, surface: "sessionInfoSection") }
        await #expect(throws: PageError.self) { try await Self.mount(provider, surface: "pane", app: "local/missing") }
    }

    /// The page asks the daemon which extension draws under a tool call (`route`), gets its answer
    /// as the daemon sent it, and mounts it on the chatWidget surface.
    @Test func routesAChatWidgetThroughTheDaemonAndMountsIt() async throws {
        let transport = FakePanelsTransport(manifest: FakePanelsTransport.everySurface())
        let client = try await Self.listedClient(transport)
        let provider = AppsPanelsPageProvider(client: client)
        let ask: JSONValue = .object(["key": .string("tool:t1"), "tool": .object(["name": .string("mcp__github__get_pull_request")])])
        let answer = try await provider.call("cmux.apps.panels.route", params: ask, context: Self.page)
        #expect(transport.routes.last?["tool"]?["name"]?.stringValue == "mcp__github__get_pull_request")
        #expect(answer["widget"]?["app"]?.stringValue == "local/customize")
        let context = try #require(answer["widget"]?["context"])
        let reply = try await provider.call(
            "cmux.apps.panels.mount",
            params: .object(["surface": .string("chatWidget"), "app": .string("local/customize"), "context": context]),
            context: Self.page)
        #expect(reply["mount_id"]?.stringValue != nil)
        await client.tail?.value
        #expect(transport.mounts.last?.interface == "cmux.chat.widget/1")
        #expect(transport.mounts.last?.context["widget"]?["key"]?.stringValue == "tool:t1")
    }

    /// `tabs.newTabApp` names an app: the New Tab page mounts its `cmux.newtab/1` only while it is
    /// installed, enabled and shown, and is refused otherwise, so the page draws cmux's own instead.
    @Test func newTabMountsOnlyAVisibleAppThatImplementsIt() async throws {
        let hiddenTransport = FakePanelsTransport(manifest: FakePanelsTransport.everySurface())
        hiddenTransport.hidden = true
        let hidden = AppsPanelsPageProvider(client: try await Self.listedClient(hiddenTransport))
        await #expect(throws: PageError.self) { try await Self.mount(hidden, surface: "newTab") }

        let without = AppsPanelsPageProvider(client: try await Self.listedClient(FakePanelsTransport()))
        await #expect(throws: PageError.self) { try await Self.mount(without, surface: "newTab") }

        let transport = FakePanelsTransport(manifest: FakePanelsTransport.everySurface())
        let client = try await Self.listedClient(transport)
        let shown = AppsPanelsPageProvider(client: client)
        #expect(try await Self.mount(shown, surface: "newTab")["mount_id"] != nil)
        await client.tail?.value
        #expect(transport.mounts.last?.interface == "cmux.newtab/1")
    }

    /// `cmux customize use` loads the app in the daemon, then a New Tab opens at once: the page's mount
    /// can arrive before the `apps-changed` list lands. It lists again and mounts instead of refusing,
    /// since a refused New Tab page draws cmux's own page for the rest of its life.
    @Test func newTabMountsAnAppTheDaemonLoadedBeforeTheMirrorHeard() async throws {
        let transport = FakePanelsTransport(manifest: FakePanelsTransport.everySurface())
        transport.listed = false
        let client = try await Self.listedClient(transport)
        #expect(client.app("local/customize") == nil)
        transport.listed = true
        let provider = AppsPanelsPageProvider(client: client)
        #expect(try await Self.mount(provider, surface: "newTab")["mount_id"] != nil)
        await client.tail?.value
        #expect(transport.mounts.last?.interface == "cmux.newtab/1")

        // An app the daemon still does not list is refused after that one list.
        await #expect(throws: PageError.self) { try await Self.mount(provider, surface: "newTab", app: "local/missing") }
    }

    /// A widget tile mounts only for a visible app that implements `cmux.widget/1`, with the page's
    /// `{place, size, instance}` (and `preview` for the Add Widget gallery) passed to the daemon.
    @Test func widgetMountsOnlyAVisibleAppThatImplementsIt() async throws {
        let hiddenTransport = FakePanelsTransport(manifest: FakePanelsTransport.everySurface())
        hiddenTransport.hidden = true
        let hidden = AppsPanelsPageProvider(client: try await Self.listedClient(hiddenTransport))
        await #expect(throws: PageError.self) { try await Self.mount(hidden, surface: "widget") }

        let without = AppsPanelsPageProvider(client: try await Self.listedClient(FakePanelsTransport()))
        await #expect(throws: PageError.self) { try await Self.mount(without, surface: "widget") }

        let transport = FakePanelsTransport(manifest: FakePanelsTransport.everySurface())
        let client = try await Self.listedClient(transport)
        let provider = AppsPanelsPageProvider(client: client)
        _ = try await provider.call("cmux.apps.panels.mount", params: .object([
            "surface": "widget", "app": "local/customize",
            "context": .object(["place": "newtab", "size": "medium", "instance": "w1", "preview": true]),
        ]), context: Self.page)
        await client.tail?.value
        let sent = try #require(transport.mounts.last)
        #expect(sent.interface == "cmux.widget/1")
        #expect(sent.context["surface"]?.stringValue == "widget")
        #expect(sent.context["place"]?.stringValue == "newtab")
        #expect(sent.context["size"]?.stringValue == "medium")
        #expect(sent.context["instance"]?.stringValue == "w1")
        #expect(sent.context["preview"]?.boolValue == true)
    }

    /// The widget ops are the daemon's `apps.widgets.*` with the page's arguments; only a person's
    /// gesture edits the layout (origin user), and visibility and meters reach only this page's mounts.
    @Test func widgetOpsPassThroughToTheDaemon() async throws {
        let transport = FakePanelsTransport(manifest: FakePanelsTransport.everySurface())
        let client = try await Self.listedClient(transport)
        let provider = AppsPanelsPageProvider(client: client)

        let listed = try await provider.call("cmux.apps.panels.widgets.list", params: .object(["place": "newtab"]), context: Self.page)
        #expect(listed["layout"]?["revision"]?.doubleValue == 3)
        #expect(transport.storeCalls.last?.op == "apps.widgets.list")
        #expect(transport.storeCalls.last?.args["place"]?.stringValue == "newtab")
        #expect(transport.storeCalls.last?.origin == .script, "a read goes as a script")

        let edit: JSONValue = .object([
            "place": "newtab", "edit": .object(["op": "add", "app": "local/customize", "size": "small"]),
            "idempotency_key": "k1",
        ])
        await #expect(throws: PageError.self) {
            try await provider.call("cmux.apps.panels.widgets.layout.edit", params: edit, context: Self.page)
        }
        #expect(transport.storeCalls.last?.op == "apps.widgets.list", "no edit without a gesture")
        _ = try await provider.call("cmux.apps.panels.widgets.layout.edit", params: edit, context: Self.click)
        let sent = try #require(transport.storeCalls.last)
        #expect(sent.op == "apps.widgets.layout.edit")
        #expect(sent.origin == .user)
        #expect(sent.args["idempotency_key"]?.stringValue == "k1")
        #expect(sent.args["edit"]?["op"]?.stringValue == "add")
        await #expect(throws: PageError.self) {
            try await provider.call("cmux.apps.panels.widgets.layout.edit", params: .object(["place": "newtab"]), context: Self.click)
        }

        let mountID = try #require(try await provider.call("cmux.apps.panels.mount", params: .object([
            "surface": "widget", "app": "local/customize",
            "context": .object(["place": "newtab", "size": "small", "instance": "w1"]),
        ]), context: Self.page)["mount_id"]?.stringValue)
        _ = try await provider.call("cmux.apps.panels.widgets.visible", params: .object(["mount_id": .string(mountID), "visible": false]),
                                    context: Self.page)
        await client.tail?.value
        #expect(transport.storeCalls.last?.op == "apps.widgets.visible")
        #expect(transport.storeCalls.last?.args["mount_id"]?.stringValue == mountID)
        #expect(transport.storeCalls.last?.args["visible"]?.boolValue == false)
        await #expect(throws: PageError.self) {
            try await provider.call("cmux.apps.panels.widgets.visible", params: .object(["mount_id": "mnt-other", "visible": true]),
                                    context: Self.page)
        }

        transport.meterMounts = [mountID, "mnt-another-page"]
        let meters = try await provider.call("cmux.apps.panels.widgets.meters", params: .object([:]), context: Self.page)
        #expect(meters["meters"]?.arrayValue?.compactMap { $0["mount_id"]?.stringValue } == [mountID])

        // Streams: every layout change reaches the page; health only for its own tiles.
        let changed = Heard()
        let health = Heard()
        let a = try await provider.subscribe("cmux.apps.panels.widgets.changed", filter: .object([:]), context: Self.page) {
            changed.events.append($0)
        }
        let b = try await provider.subscribe("cmux.apps.panels.widgets.health", filter: .object([:]), context: Self.page) {
            health.events.append($0)
        }
        transport.onEvent?(.widgetsChanged(revision: 4, place: "newtab"))
        #expect(changed.events.last?["revision"]?.doubleValue == 4)
        #expect(changed.events.last?["place"]?.stringValue == "newtab")
        transport.onEvent?(.widgetHealth(mountID: "mnt-another-page", stale: true, reason: "boom", retryMilliseconds: 1000))
        #expect(health.events.isEmpty)
        transport.onEvent?(.widgetHealth(mountID: mountID, stale: true, reason: "boom", retryMilliseconds: 2000))
        #expect(health.events.last?["stale"]?.boolValue == true)
        #expect(health.events.last?["reason"]?.stringValue == "boom")
        #expect(health.events.last?["retry_ms"]?.doubleValue == 2000)
        _ = (a, b)
    }

    @Test func hoverCardMountsOnlyTheUsersOwnApp() async throws {
        let transport = FakePanelsTransport(manifest: FakePanelsTransport.everySurface(id: "local/other"))
        let client = try await Self.listedClient(transport)
        let provider = AppsPanelsPageProvider(client: client)
        await #expect(throws: PageError.self) { try await Self.mount(provider, surface: "hoverCard", app: "local/other") }
        #expect(try await Self.mount(provider, surface: "pane", app: "local/other")["mount_id"] != nil)
    }

    @Test func forwardsEachStatusChangeOnTheSceneStream() async throws {
        let transport = FakePanelsTransport(manifest: FakePanelsTransport.everySurface())
        let client = try await Self.listedClient(transport)
        let provider = AppsPanelsPageProvider(client: client)
        let mountID = try #require(try await Self.mount(provider, surface: "pane")["mount_id"]?.stringValue)
        await client.tail?.value
        let box = Heard()
        let subscription = try await provider.subscribe("cmux.apps.panels.scene", filter: .object(["mount_id": .string(mountID)]),
                                                        context: Self.page) { box.events.append($0) }
        #expect(box.events.map { $0["status"]?.stringValue } == ["loading"])

        transport.onEvent?(.scene(mountID: mountID, ops: [.create(id: "t", type: "Text", props: ["text": "Hi"]), .root(id: "t")]))
        #expect(box.events.last?["status"]?.stringValue == "ready")
        #expect(box.events.dropLast().last?["ops"] != nil, "the scene goes out before the status it caused")

        transport.onEvent?(.mountFailed(mountID: mountID, reason: "init: Error: nope"))
        #expect(box.events.last?["status"]?.stringValue == "failed")
        #expect(box.events.last?["reason"]?.stringValue == "init: Error: nope")
        let count = box.events.count
        // The same status again sends nothing.
        transport.onEvent?(.mountFailed(mountID: mountID, reason: "init: Error: nope"))
        #expect(box.events.count == count)

        transport.availability = .unavailable(.notConnected)
        transport.onEvent?(.availability(.unavailable(.notConnected)))
        #expect(box.events.last?["status"]?.stringValue == "disconnected")
        #expect(box.events.last?["reason"]?.stringValue?.isEmpty == false)
        #expect(box.events.allSatisfy { $0["mount_id"]?.stringValue == mountID })
        _ = subscription
    }

    /// A saved script that does not load keeps every drawn view of the app on the script before it
    /// (``AppSceneModel/reloadFailure``): each surface's page hears the refused save, a page that
    /// subscribes later hears it too, and the next good save's reset scene clears it.
    @Test func forwardsAndClearsTheRefusedSaveOnEverySurface() async throws {
        let transport = FakePanelsTransport(manifest: FakePanelsTransport.everySurface())
        let client = try await Self.listedClient(transport)
        let provider = AppsPanelsPageProvider(client: client)
        let reason = "init: SyntaxError: expecting ';' at main.js:2:12"
        let drawn: [AppSceneOp] = [.create(id: "t", type: "Text", props: ["text": "Hi"]), .root(id: "t")]
        var heard: [(mountID: String, box: Heard, subscription: PageSubscription)] = []
        for (surface, section) in [("pane", nil), ("sessionInfoSection", "cmux.session.info.section/1"),
                                   ("sidebarSection", "cmux.section/1"), ("hoverCard", nil)] as [(String, String?)] {
            let mountID = try #require(try await Self.mount(provider, surface: surface, section: section)["mount_id"]?.stringValue)
            await client.tail?.value
            let box = Heard()
            let subscription = try await provider.subscribe("cmux.apps.panels.scene", filter: .object(["mount_id": .string(mountID)]),
                                                            context: Self.page) { box.events.append($0) }
            #expect(!box.events.contains { $0["reload_failure"] != nil }, "a mount with no refused save says nothing of one")
            transport.onEvent?(.scene(mountID: mountID, ops: drawn))
            #expect(box.events.last?["status"]?.stringValue == "ready")
            heard.append((mountID, box, subscription))
        }

        transport.onEvent?(.reloadFailed(app: "local/customize", reason: reason))
        for (mountID, box, _) in heard {
            #expect(box.events.last?["mount_id"]?.stringValue == mountID)
            #expect(box.events.last?["reload_failure"]?["reason"]?.stringValue == reason)
            let count = box.events.count
            // The same refused save again sends nothing.
            transport.onEvent?(.reloadFailed(app: "local/customize", reason: reason))
            #expect(box.events.count == count)
        }

        // A page that subscribes after the refused save hears it with the status.
        let (paneID, _, _) = try #require(heard.first)
        let late = Heard()
        let lateSubscription = try await provider.subscribe("cmux.apps.panels.scene", filter: .object(["mount_id": .string(paneID)]),
                                                            context: Self.page) { late.events.append($0) }
        #expect(late.events.map { $0["status"]?.stringValue } == ["ready", nil])
        #expect(late.events.last?["reload_failure"]?["reason"]?.stringValue == reason)

        // The next good save resets the scene: the mark goes, after the scene that replaced it.
        transport.onEvent?(.scene(mountID: paneID, ops: drawn, reset: true))
        #expect(late.events.last?["reload_failure"] == .null)
        #expect(late.events.dropLast().last?["ops"] != nil)
        #expect(heard.first?.box.events.last?["reload_failure"] == .null)
        _ = (heard, lateSubscription)
    }

    @Test func reloadIsGestureOnlyAndMountsTheAppAgain() async throws {
        let transport = FakePanelsTransport(manifest: FakePanelsTransport.everySurface())
        let client = try await Self.listedClient(transport)
        let provider = AppsPanelsPageProvider(client: client)
        let mountID = try #require(try await Self.mount(provider, surface: "pane")["mount_id"]?.stringValue)
        await client.tail?.value
        let box = Heard()
        let subscription = try await provider.subscribe("cmux.apps.panels.scene", filter: .object(["mount_id": .string(mountID)]),
                                                        context: Self.page) { box.events.append($0) }
        transport.onEvent?(.mountFailed(mountID: mountID, reason: "init: Error: nope"))
        #expect(box.events.last?["status"]?.stringValue == "failed")
        let mounted = transport.mounts.count

        let reload: JSONValue = .object(["mount_id": .string(mountID)])
        await #expect(throws: PageError.self) { try await provider.call("cmux.apps.panels.reload", params: reload, context: Self.page) }
        await client.tail?.value
        #expect(transport.mounts.count == mounted, "a reload without the person's gesture runs nothing")

        _ = try await provider.call("cmux.apps.panels.reload", params: reload, context: Self.click)
        await client.tail?.value
        #expect(transport.mounts.count == mounted + 1)
        // The failed view loads again; no supervisor event says so, the model does.
        for _ in 0..<100 where box.events.last?["status"]?.stringValue != "loading" { await Task.yield() }
        #expect(box.events.last?["status"]?.stringValue == "loading")

        await #expect(throws: PageError.self) {
            try await provider.call("cmux.apps.panels.reload", params: .object(["mount_id": "nope"]), context: Self.click)
        }
        _ = subscription
    }

    @Test func layoutKeepsEachMountsReportedHeight() async throws {
        let transport = FakePanelsTransport(manifest: FakePanelsTransport.everySurface())
        let client = try await Self.listedClient(transport)
        let provider = AppsPanelsPageProvider(client: client)
        let heard = Heard()
        provider.onLayout = { heard.events.append(.string("\($0) \($1)")) }
        let mountID = try #require(try await Self.mount(provider, surface: "sidebarSection", section: "cmux.section/1")["mount_id"]?.stringValue)
        #expect(provider.reportedHeight(mountID: mountID) == nil)

        for height in [120.0, 120.0, 64.0] {
            _ = try await provider.call("cmux.apps.panels.layout", params: .object(["mount_id": .string(mountID), "height": .number(height)]),
                                        context: Self.page)
        }
        #expect(provider.reportedHeight(mountID: mountID) == 64)
        #expect(heard.events == [.string("\(mountID) 120.0"), .string("\(mountID) 64.0")])

        await #expect(throws: PageError.self) {
            try await provider.call("cmux.apps.panels.layout", params: .object(["mount_id": .string(mountID), "height": .number(-1)]), context: Self.page)
        }
        await #expect(throws: PageError.self) {
            try await provider.call("cmux.apps.panels.layout", params: .object(["mount_id": "nope", "height": .number(10)]), context: Self.page)
        }
        _ = try await provider.call("cmux.apps.panels.unmount", params: .object(["mount_id": .string(mountID)]), context: Self.page)
        #expect(provider.reportedHeight(mountID: mountID) == nil)
    }

    @Test func servesOnlyImagesInsideTheMountsBundle() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "panels-bundle-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let bundle = root.appending(path: "app", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: bundle.appending(path: "assets", directoryHint: .isDirectory), withIntermediateDirectories: true)
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: bundle.appending(path: "assets/logo one.png"))
        try Data("secret".utf8).write(to: root.appending(path: "outside.png"))
        try Data("text".utf8).write(to: bundle.appending(path: "notes.txt"))
        try FileManager.default.createSymbolicLink(at: bundle.appending(path: "escape.png"), withDestinationURL: root.appending(path: "outside.png"))

        let transport = FakePanelsTransport(manifest: FakePanelsTransport.everySurface(), bundleDirectory: bundle.path)
        let client = try await Self.listedClient(transport)
        let provider = AppsPanelsPageProvider(client: client)
        // A page whose host does not serve the prefixes gets no asset or symbol base.
        let unserved = try await Self.mount(provider, surface: "pane")
        #expect(unserved["asset_base"] == nil && unserved["symbol_base"] == nil)
        provider.servesBundleImages = true
        let reply = try await Self.mount(provider, surface: "pane")
        let mountID = try #require(reply["mount_id"]?.stringValue)
        #expect(reply["asset_base"]?.stringValue == "/__appbundle/\(mountID)/")
        #expect(reply["symbol_base"]?.stringValue == "/__appsymbol/")
        #expect(PageDescriptor.agent.dynamicPrefixes.contains(AppsPanelsPageProvider.bundlePrefix))

        func get(_ path: [String]) async -> PageResource? {
            // The provider reads the checked path, never the URL.
            await provider.resource(for: PageResourceRequest(prefix: AppsPanelsPageProvider.bundlePrefix, path: path,
                                                             url: URL(fileURLWithPath: "/")))
        }
        let image = await get([mountID, "assets", "logo%20one.png"])
        #expect(image?.data == Data([0x89, 0x50, 0x4E, 0x47]))
        #expect(image?.mimeType == "image/png")
        #expect(await get([mountID, "%2E%2E", "outside.png"]) == nil, "encoded traversal")
        #expect(await get([mountID, "assets%2F..%2F..%2Foutside.png"]) == nil, "an encoded separator")
        #expect(await get([mountID, "escape.png"]) == nil, "a symlink out of the bundle")
        #expect(await get([mountID, "notes.txt"]) == nil, "only images")
        #expect(await get(["mnt-someone-else", "assets", "logo%20one.png"]) == nil, "another page's mount")

        // Any SF Symbol a scene names, as the native renderer draws it (AppSceneSymbolImages).
        func symbol(_ path: [String]) async -> PageResource? {
            await provider.resource(for: PageResourceRequest(prefix: AppsPanelsPageProvider.symbolPrefix, path: path,
                                                             url: URL(fileURLWithPath: "/")))
        }
        let cup = await symbol(["cup.and.saucer.png"])
        #expect(cup?.mimeType == "image/png" && cup?.data.isEmpty == false)
        #expect(await symbol(["cup.and.saucer"]) == nil, "only .png")
        #expect(await symbol(["%2E%2E%2Fsecret.png"]) == nil, "not a symbol name")
        #expect(await symbol([mountID, "cup.and.saucer.png"]) == nil, "one component")
    }
}

@MainActor
private final class Heard {
    var events: [JSONValue] = []
}

@MainActor
private final class FakePanelsTransport: AppsTransport {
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
