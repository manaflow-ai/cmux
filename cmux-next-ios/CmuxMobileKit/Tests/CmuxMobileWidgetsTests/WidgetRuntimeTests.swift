import Foundation
import Testing
@testable import CmuxMobileWidgets

/// Agent Widgets' runtime (verify/agent-widgets.md): the sandbox, the limits, the starters at
/// every size, and reading an agent's reply.
struct WidgetRuntimeTests {
    private func render(_ source: String, family: AgentWidgetFamily = .medium, snapshot: CmuxWidgetSnapshot = .sample(), state: WidgetValue = .object([:])) -> Result<WidgetRenderOutput, WidgetRunError> {
        WidgetRuntime.render(AgentWidgetSpec(name: "t", prompt: "", source: source, state: state), snapshot: snapshot, context: WidgetRenderContext(family: family))
    }

    @Test(arguments: WidgetStarters.all)
    func everyStarterRendersAtEverySizeWithDataAndWithout(_ starter: WidgetStarters.Starter) throws {
        for snapshot in [CmuxWidgetSnapshot.sample(), .empty] {
            for family in AgentWidgetFamily.allCases {
                let output = try render(starter.source, family: family, snapshot: snapshot).get()
                #expect(output.tree.nodeCount >= 1, "\(starter.id) \(family)")
                if family == .inline {
                    // The Lock Screen's inline slot draws one line of text.
                    #expect(output.tree.type == "text" || output.tree.type == "root", "\(starter.id) inline is \(output.tree.type)")
                }
            }
        }
    }

    @Test func theScriptSeesNoNativeFunctions() throws {
        let output = try render("""
        function render(ctx) {
          var found = ["fetch", "XMLHttpRequest", "setTimeout", "setInterval", "require", "process", "webkit", "window", "document", "importScripts"]
            .filter(function (name) { return typeof globalThis[name] !== "undefined"; });
          return ui.text(found.join(",") || "none");
        }
        """).get()
        #expect(output.tree.string("value") == "none")
    }

    @Test func dataComesFromTheSnapshot() throws {
        let output = try render("function render() { return ui.text(cmux.agents({ state: 'waiting' })[0].name + '|' + cmux.pullRequests().length + '|' + cmux.connected()); }").get()
        #expect(output.tree.string("value") == "Proration fix|4|true")
    }

    @Test func aRunawayScriptStopsAtTheDeadline() {
        let start = Date()
        let result = render("function render() { for (;;) {} }")
        #expect(result == .failure(.timedOut))
        #expect(Date().timeIntervalSince(start) < WidgetLimits.runDeadline + 1)
    }

    @Test func aTimedOutWidgetIsDisabledUntilEdited() {
        let store = WidgetStore(blobs: MemoryWidgetBlobStore())
        let spec = AgentWidgetSpec(name: "spin", prompt: "", source: "function render() { while (true) {} }")
        store.save(spec)
        _ = WidgetActionRunner.render(spec: spec, family: .small, now: Date(), store: store)
        let saved = store.spec(id: spec.id)
        #expect(saved?.disabledReason != nil)
        #expect(WidgetRuntime.render(saved!, snapshot: .empty, context: .init(family: .small)).isDisabled)
    }

    @Test func thrownErrorsCarryTheMessage() {
        guard case .failure(.script(let message)) = render("function render() { throw new Error('boom'); }") else {
            Issue.record("expected a script error")
            return
        }
        #expect(message.contains("boom"))
    }

    @Test func aScriptWithoutRenderFails() {
        guard case .failure(.script(let message)) = render("var x = 1;") else {
            Issue.record("expected a script error")
            return
        }
        #expect(message.contains("render"))
    }

    @Test func treesOverTheLimitAreRefused() {
        let result = render("function render() { var a = []; for (var i = 0; i < 400; i++) a.push(ui.text('x')); return ui.vstack(a); }")
        guard case .failure(.tooLarge) = result else {
            Issue.record("expected tooLarge, got \(result)")
            return
        }
    }

    @Test func unknownComponentsAreDropped() throws {
        let output = try render("function render() { return ui.vstack([{ type: 'webview', props: { url: 'https://x' }, children: [] }, ui.text('ok')]); }").get()
        #expect(output.tree.children.map(\.type) == ["text"])
    }

    /// The scoreboard's dark background drew its "WIN RATE" label in light mode's black: a root
    /// with a fixed background names its scheme, and the tree keeps it for the renderer.
    @Test func aFixedDarkWidgetNamesItsScheme() throws {
        let output = try WidgetRuntime.render(WidgetStarters.scoreboard.spec(), snapshot: .sample(), context: WidgetRenderContext(family: .large)).get()
        #expect(output.tree.type == "root")
        #expect(output.tree.string("scheme") == "dark")
    }

    @Test func actionsKeepState() throws {
        var spec = WidgetStarters.scoreboard.spec()
        for action in ["wins.plus", "wins.plus", "losses.plus", "wins.minus"] {
            spec.state = try WidgetRuntime.perform(action: action, value: nil, spec: spec, snapshot: .empty, context: .init(family: .small)).get()
        }
        #expect(spec.state.object?["wins"]?.number == 1)
        #expect(spec.state.object?["losses"]?.number == 1)
        let tree = try WidgetRuntime.render(spec, snapshot: .empty, context: .init(family: .inline)).get().tree
        #expect(tree.string("value") == "W 1 – L 1")
    }

    @Test func asksAreRecordedUntilAnswered() throws {
        let store = WidgetStore(blobs: MemoryWidgetBlobStore())
        let spec = WidgetStarters.brief.spec()
        _ = WidgetActionRunner.render(spec: spec, family: .medium, now: Date(), store: store)
        #expect(store.pendingAsks().count == 0) // empty snapshot: no workspaces, nothing to ask
        store.write(snapshot: .sample())
        _ = WidgetActionRunner.render(spec: spec, family: .medium, now: Date(), store: store)
        let ask = try #require(store.pendingAsks().first)
        store.record(answer: .init(text: "All good.", at: Date()), for: ask.prompt)
        store.clearAsk(prompt: ask.prompt)
        let output = try WidgetRuntime.render(spec, snapshot: store.snapshot(), context: .init(family: .inline)).get()
        #expect(output.tree.string("value") == "All good.")
        #expect(output.asks.isEmpty)
    }

    @Test func extractsTheScriptAndTitleFromAReply() throws {
        let reply = """
        **Standup timer**

        Here you go:
        ```javascript
        function render(ctx) { return ui.text("hi"); }
        ```
        It handles every size.
        """
        let draft = try #require(WidgetAuthoringGuide.extract(from: reply))
        #expect(draft.source.contains("function render"))
        #expect(draft.title == "Standup timer")
        #expect(WidgetAuthoringGuide.extract(from: "Sorry, I can't.") == nil)
        #expect(WidgetStudioModel.notes(in: reply, dropping: draft.title) == "Here you go:\nIt handles every size.")
    }

    @Test func storeKeepsOrderAndAnswersAcrossSnapshots() {
        let store = WidgetStore(blobs: MemoryWidgetBlobStore())
        let first = WidgetStarters.agents.spec(), second = WidgetStarters.scoreboard.spec()
        store.save(first)
        store.save(second)
        #expect(store.specs().map(\.id) == [first.id, second.id])
        store.move(ids: [second.id, first.id])
        #expect(store.specs().map(\.id) == [second.id, first.id])
        store.delete(id: second.id)
        #expect(store.specs().map(\.id) == [first.id])

        store.record(answer: .init(text: "a", at: Date()), for: "q")
        #expect(store.write(snapshot: .sample()))
        #expect(store.snapshot().answers["q"]?.text == "a")
        #expect(!store.write(snapshot: store.snapshot()))
    }
}

extension Result where Failure == WidgetRunError {
    var isDisabled: Bool {
        if case .failure(.disabled) = self { return true }
        return false
    }
}
