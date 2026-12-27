#if DEBUG && os(iOS)
import CmuxMobileAgentChat
import CmuxMobileBrowserStream
import CmuxMobileModel
import CmuxMobileTransport
import CmuxMobileWorkspaces
import Foundation
import Observation
import SwiftUI

/// Live Build on scripted data, for simulator screenshots and recordings. The Mac, the agent and
/// the voice are scripted; the screen, the chat store, the tab placement, the `localhost`
/// forwarder, the web view and the page's live update over it are the app's own.
///
/// `-cmux-mobile-live-build demo|start|empty|slow|server-down|offline|permission`, with
/// `CMUX_MOBILE_VOICE_MODE_DEMO=1` (or `fail`; unset: no key) and
/// `CMUX_MOBILE_VOICE_MODE_DEMO_PROMPT="first|second"` for the voice.
/// `-cmux-mobile-gallery-appearance light|dark` picks the scheme, `-cmux-mobile-live-build-port N` the port.
@MainActor
public struct LiveBuildDemoRoot: View {
    public static var isRequested: Bool {
        ProcessInfo.processInfo.arguments.contains("-cmux-mobile-live-build")
    }

    @State private var fixture: LiveBuildDemoFixture

    public init() {
        _fixture = State(initialValue: DemoFixtures.once { LiveBuildDemoFixture(arguments: ProcessInfo.processInfo.arguments) })
    }

    public var body: some View {
        LiveBuildDemoStage(source: fixture.source, tabID: LiveBuildDemoFixture.chatID, voice: .voiceMode)
            .preferredColorScheme(fixture.scheme)
            .task { await fixture.run() }
    }
}

@MainActor
private final class LiveBuildDemoFixture {
    static let macID = "demo-live-mac", chatID = "live-chat", appID = "live-app"
    let source: WorkspaceTabsSource
    let scheme: ColorScheme?
    private let scene: String
    private let agent: LiveBuildDemoAgent

    init(arguments: [String]) {
        func value(_ flag: String) -> String? {
            arguments.firstIndex(of: flag).flatMap { i in arguments.indices.contains(i + 1) ? arguments[i + 1] : nil }
        }
        let scene = value("-cmux-mobile-live-build") ?? "demo"
        let port = UInt16(value("-cmux-mobile-live-build-port") ?? "") ?? 38621
        let url = URL(string: "http://localhost:\(port)/")
        let macName = "MacBook Pro"
        let chat = WorkspaceTab(id: Self.chatID, kind: .agent, title: "Daybreak", harness: "claude")
        let app = WorkspaceTab(id: Self.appID, kind: .browser, title: "Daybreak", url: url)
        let opensLater = scene == "empty" || scene == "start"
        let workspace = Workspace(id: "live-workspace", macID: Self.macID, title: "daybreak", directory: "~/Development/daybreak",
                                  tabs: opensLater ? [chat] : [chat, app], lastActivityAt: Date())
        let team = Team(id: "personal-demo", name: "Personal", macs: [MacDevice(id: Self.macID, name: macName, isOnline: true)])
        let store = AppStore(teams: [team], activeTeamID: team.id, workspaces: [workspace], feed: [], tabMemory: .inMemory())
        let server = LiveBuildDemoServer(delay: scene == "slow" ? .seconds(600) : .zero)
        let native = NativeBrowserTabs.unsaved()
        native.preference = { .phone }
        native.mirrorAvailable = { _ in false }
        native.macForwardsLocalhost = { _ in true }
        native.macName = { _ in macName }
        native.forwarder = LocalhostForwarder { _, port in
            // As the Mac's host refuses a port with nothing on it (`localhost.rs`).
            if scene == "server-down" {
                throw LinkError(code: "unavailable", message: "Nothing is listening on port \(port) on this Mac.")
            }
            return server.connect()
        }
        native.listed(macID: Self.macID, browserTabs: [])
        if !opensLater { native.listed(macID: Self.macID, browserTabs: [(id: app.id, url: url)]) }
        let agent = LiveBuildDemoAgent(asksFirst: scene == "permission") {
            server.advance()
            // `start`: the agent's first turn starts the dev server and opens it.
            guard scene == "start", store.workspace(id: workspace.id)?.tabs.contains(where: { $0.id == app.id }) == false else { return }
            native.listed(macID: Self.macID, browserTabs: [(id: app.id, url: url)])
            store.appendTab(app, to: workspace.id)
        }
        let sessions = AgentSessionDirectory()
        sessions.makeSource = { _ in agent }
        self.scene = scene
        self.agent = agent
        let look = value("-cmux-mobile-gallery-appearance")
        scheme = look == "dark" ? .dark : look == "light" ? .light : nil
        source = WorkspaceTabsSource(store: store, workspaceID: workspace.id, sessions: sessions, native: native,
                                     streamed: StreamedBrowserDirectory(), cardPictures: nil)
    }

    /// `offline`: the Mac goes away once the app's page is up.
    func run() async {
        guard scene == "offline" else { return }
        do { try await Task.sleep(for: .seconds(4)) } catch { return }
        agent.isOffline = true
    }
}

/// The scripted agent: each prompt is one turn with a read, an edit that reaches the dev server,
/// and one sentence. Its pauses pace a recording; nothing waits on them.
@MainActor
@Observable
private final class LiveBuildDemoAgent: AgentSessionSource {
    @ObservationIgnored let summary = AgentSessionSummary(
        id: LiveBuildDemoFixture.chatID, name: "Daybreak", harness: "claude", agentName: "Claude", cwd: "~/Development/daybreak",
        workspaceTitle: "daybreak", macName: "MacBook Pro", status: .ready, macID: LiveBuildDemoFixture.macID)
    var isOffline = false
    @ObservationIgnored private let asksFirst: Bool
    @ObservationIgnored private let edited: @MainActor () -> Void
    @ObservationIgnored private var continuation: AsyncStream<AgentSessionEvent>.Continuation?
    @ObservationIgnored private var turns = 0
    @ObservationIgnored private var approval: CheckedContinuation<Void, Never>?

    private static let work: [(file: String, old: String, new: String, said: String)] = [
        ("Hero.tsx", "<h1>Daybreak</h1>", "<h1 className=\"sunrise\">Good morning.</h1>",
         "The header is a sunrise now, with a warmer greeting."),
        ("Menu.tsx", "return null", "return <Menu items={drinks} />",
         "I added the menu with three drinks and prices."),
        ("Order.tsx", "return null", "return <OrderBar total={total} />",
         "Tap a drink and the order button adds it up."),
    ]

    init(asksFirst: Bool, edited: @escaping @MainActor () -> Void) {
        self.asksFirst = asksFirst
        self.edited = edited
    }

    func events() -> AsyncStream<AgentSessionEvent> {
        let (stream, continuation) = AsyncStream<AgentSessionEvent>.makeStream(bufferingPolicy: .unbounded)
        self.continuation = continuation
        return stream
    }

    func send(_ intent: AgentClientIntent) {
        switch intent {
        case .prompt(let text, _, _, let promptID, _):
            Task { await turn(text, promptID: promptID) }
        case .respondPermission(let id, let option):
            continuation?.yield(.permissionDecision(permissionId: id, optionId: option))
            approval?.resume()
            approval = nil
        default:
            break
        }
    }

    private func turn(_ text: String, promptID: String) async {
        let id = "live-turn-\(turns)", step = Self.work[turns % Self.work.count]
        turns += 1
        let path = "src/\(step.file)"
        func emit(_ event: AgentSessionEvent) { continuation?.yield(event) }
        func pause(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }
        emit(.userMessage(text: text, promptId: promptID, turnId: id, attachments: [], at: Date()))
        emit(.turnStarted(turnId: id, at: Date()))
        await pause(0.8)
        emit(.update(.toolCall(ACPToolCall(id: "\(id)-read", title: "Read \(step.file)", kind: .read, status: .completed,
                                           content: [.content(.text(step.old))], locations: [.init(path: path)]))))
        await pause(1)
        let edit = ACPToolCall(id: "\(id)-edit", title: "Edit \(step.file)", kind: .edit, status: .completed,
                               content: [.diff(path: path, oldText: step.old, newText: step.new)], locations: [.init(path: path)])
        if asksFirst {
            emit(.permissionRequest(ACPPermissionRequest(id: "\(id)-ask", toolCall: edit, options: [
                ACPPermissionOption(id: "allow", name: "Allow", kind: .allowOnce),
                ACPPermissionOption(id: "deny", name: "Deny", kind: .rejectOnce),
            ])))
            await withCheckedContinuation { approval = $0 }
        }
        emit(.update(.toolCall(edit)))
        await pause(0.9)
        edited()
        await pause(0.5)
        emit(.update(.agentMessageChunk(text: step.said, messageId: "\(id)-said")))
        emit(.turnResult(turnId: id, status: .completed, errorText: nil, at: Date()))
    }
}

/// The Mac's dev server: one page at the agent's current step, and `/events`, which its live
/// update client (`/@vite/client`, Vite's own path) listens to and swaps the page's body on.
private final class LiveBuildDemoServer: Sendable {
    private struct State {
        var step = 0
        var listeners: [LiveBuildDemoChannel] = []
    }

    private let state = Mutexed(State())
    let delay: Duration

    init(delay: Duration) { self.delay = delay }

    func connect() -> LiveBuildDemoChannel { LiveBuildDemoChannel(server: self) }

    func advance() {
        let listeners = state.withLock { state in
            state.step += 1
            return state.listeners
        }
        for listener in listeners { listener.push(Data("data: update\n\n".utf8)) }
    }

    func answer(_ path: String, on channel: LiveBuildDemoChannel) {
        switch path {
        case "/events":
            state.withLock { $0.listeners.append(channel) }
            channel.push(Data("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-store\r\n\r\n: open\n\n".utf8))
        case "/@vite/client":
            respond(Self.client, type: "text/javascript", on: channel)
        case "/":
            respond(Self.page(step: state.withLock { $0.step }), type: "text/html; charset=utf-8", on: channel)
        default:
            channel.push(Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n".utf8))
        }
    }

    private func respond(_ body: String, type: String, on channel: LiveBuildDemoChannel) {
        let head = "HTTP/1.1 200 OK\r\nContent-Type: \(type)\r\nContent-Length: \(body.utf8.count)\r\nCache-Control: no-store\r\n\r\n"
        channel.push(Data((head + body).utf8))
    }

    private static let client = """
    new EventSource('/events').onmessage = async () => {
      const next = new DOMParser().parseFromString(await (await fetch('/')).text(), 'text/html');
      const swap = () => document.querySelector('main').replaceWith(document.adoptNode(next.querySelector('main')));
      document.startViewTransition ? document.startViewTransition(swap) : swap();
    };
    const loads = Number(sessionStorage.loads || 0) + 1;
    sessionStorage.loads = loads;
    document.querySelector('.loads').textContent = `Loads: ${loads}`;
    let total = 0;
    document.addEventListener('click', event => {
      const price = event.target.closest('[data-price]')?.dataset.price, order = document.querySelector('.order');
      if (!price || !order) return;
      total += Number(price);
      order.textContent = `Order · $${total.toFixed(2)}`;
    });
    """

    private static func page(step: Int) -> String {
        let hero = step == 0
            ? "<header class=\"plain\"><h1>Daybreak</h1><p>Coffee shop</p></header>"
            : "<header class=\"sunrise\"><p>Daybreak Coffee</p><h1>Good morning.</h1><p>Open until 4 today</p></header>"
        let drinks = [("Flat white", "4.50"), ("Cold brew", "5.00"), ("Honey cortado", "4.75")]
        let menu = step < 2 ? "" : "<section>" + drinks.map { name, price in
            "<button data-price=\"\(price)\"><b>\(name)</b><span>$\(price)</span></button>"
        }.joined() + "</section>"
        let order = step < 3 ? "" : "<div class=\"order\">Order · $0.00</div>"
        return """
        <!doctype html><html lang="en"><head><meta name="viewport" content="width=device-width,initial-scale=1">
        <title>Daybreak</title><script type="module" src="/@vite/client"></script>
        <style>
        :root{color-scheme:light dark;--bg:#fff;--ink:#1f1a17;--quiet:#75695f;--card:#f6f1ec}
        @media (prefers-color-scheme:dark){:root{--bg:#171311;--ink:#f7efe8;--quiet:#b3a498;--card:#261f1b}}
        *{box-sizing:border-box}
        body{margin:0;background:var(--bg);color:var(--ink);font:17px/1.4 -apple-system,system-ui,sans-serif}
        h1{margin:0;font-size:34px;letter-spacing:-.02em} p{margin:4px 0}
        header{padding:40px 22px 28px} .plain p{color:var(--quiet)}
        .sunrise{padding-top:72px;color:#fff;background:linear-gradient(165deg,#b5432e,#e2753a 55%,#f0a54a)}
        section{display:grid;gap:10px;padding:18px 16px 110px}
        button{display:flex;justify-content:space-between;width:100%;padding:18px;border:0;border-radius:16px;
          background:var(--card);color:var(--ink);font:inherit;text-align:left}
        button:active{opacity:.6} button span{color:var(--quiet)}
        .order{position:fixed;left:16px;right:16px;bottom:16px;padding:17px;border-radius:999px;background:#b5432e;
          color:#fff;font-weight:600;text-align:center}
        .loads{position:absolute;top:0;width:1px;height:1px;margin:0;overflow:hidden;white-space:nowrap;opacity:.01}
        </style></head><body><main>\(hero)\(menu)\(order)</main><p class="loads"></p></body></html>
        """
    }
}

/// One connection to the scripted dev server.
private final class LiveBuildDemoChannel: LinkChannel {
    let id: UInt32 = 1
    private let server: LiveBuildDemoServer
    private let request = Mutexed(Data())
    private let stream: AsyncStream<Data>
    private let replies: AsyncStream<Data>.Continuation

    init(server: LiveBuildDemoServer) {
        self.server = server
        (stream, replies) = AsyncStream<Data>.makeStream()
    }

    func push(_ data: Data) { replies.yield(data) }

    func send(_ data: Data) async throws {
        let paths: [String] = request.withLock { request in
            request.append(data)
            var paths: [String] = []
            while let end = request.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: request[..<end.lowerBound], as: UTF8.self)
                request = Data(request[end.upperBound...])
                paths.append(head.split(separator: " ").dropFirst().first.map(String.init) ?? "/")
            }
            return paths
        }
        guard !paths.isEmpty else { return }
        if server.delay > .zero { try await Task.sleep(for: server.delay) }
        for path in paths { server.answer(path, on: self) }
    }

    func receive() async throws -> Data? {
        var next = stream.makeAsyncIterator()
        return await next.next()
    }

    func close(code: String, reason: String) async { replies.finish() }
}

/// A value behind a lock (the channel's callbacks come from any thread).
private final class Mutexed<Value>: @unchecked Sendable {
    private var value: Value
    private let lock = NSLock()

    init(_ value: sending Value) { self.value = value }

    func withLock<Result>(_ body: (inout Value) -> Result) -> Result { lock.withLock { body(&value) } }
}
#endif
