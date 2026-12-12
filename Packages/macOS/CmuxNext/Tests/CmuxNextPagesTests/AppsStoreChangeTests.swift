import AppKit
import CmuxNextPages
import CmuxNextSettings
import Testing

/// `cmux apps install|remove` (AppsStoreChange) through the App Store's confirming provider: the
/// consent card names the app and the deploy target, a decline changes nothing, and only an
/// approved change reaches the supervisor as the user's.
@MainActor
struct AppsStoreChangeTests {
    @MainActor final class Presenter: PageConfirmationPresenter {
        var answer: Bool
        var shown: [PageConfirmation] = []
        init(answer: Bool) { self.answer = answer }
        func confirm(_ confirmation: PageConfirmation, anchor: NSView?) async -> Bool {
            shown.append(confirmation)
            return answer
        }
    }

    @MainActor final class Owner: PageProvider {
        var calls: [(op: String, params: JSONValue, context: PageCallContext)] = []
        var error: PageError?
        func call(_ op: String, params: JSONValue, context: PageCallContext) async throws -> JSONValue {
            calls.append((op, params, context))
            if let error { throw error }
            return .object([:])
        }
        func subscribe(_ stream: String, filter: JSONValue, context: PageCallContext,
                       onEvent: @escaping @MainActor (JSONValue) -> Void) async throws -> PageSubscription { PageSubscription {} }
    }

    private func store(_ owner: Owner, _ presenter: Presenter) -> ConfirmingPageProvider {
        ConfirmingPageProvider(inner: owner, presenter: presenter) { op, params in
            AppsPageConfirmations().confirmation(op: op, params: params, detail: ["name": "Hello Deploy", "scopes": []])
        }
    }

    @Test func anApprovedInstallWithADeployTargetReachesTheOwnerAsTheUser() async throws {
        let owner = Owner(), presenter = Presenter(answer: true)
        let change = AppsStoreChange(kind: .install, app: " manaflow-ai/hello-deploy ", deploy: "self-hosted:build-01", idempotencyKey: "k1")
        #expect(await change.send(through: store(owner, presenter)) == .done)
        let card = try #require(presenter.shown.first)
        #expect(card.kind == .install && card.name == "Hello Deploy")
        #expect(card.lines.contains { $0.contains("self-hosted:build-01") }, "the card names the machine")
        let call = try #require(owner.calls.first)
        #expect(call.op == "cmux.apps.install")
        #expect(call.context.origin == "user" && call.context.confirmed)
        #expect(call.params["app"]?.stringValue == "manaflow-ai/hello-deploy")
        #expect(call.params["deploy"]?["target"]?.stringValue == "self-hosted:build-01")
        #expect(call.params["idempotency_key"]?.stringValue == "k1")
    }

    @Test func anApprovedGitInstallCarriesTheCommitItsCardShowed() async throws {
        let owner = Owner(), presenter = Presenter(answer: true)
        let provider = ConfirmingPageProvider(inner: owner, presenter: presenter) { op, params in
            AppsPageConfirmations().confirmation(op: op, params: params, detail: [
                "name": "Hello", "scopes": [],
                "repository": "https://github.com/octo/hello",
                "commit": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            ])
        }
        let change = AppsStoreChange(kind: .install, app: "github.com/octo/hello", idempotencyKey: "k")
        #expect(await change.send(through: provider) == .done)
        let call = try #require(owner.calls.first)
        #expect(call.params["commit"]?.stringValue == "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
    }

    @Test func aDeclinedCardChangesNothing() async {
        let owner = Owner(), presenter = Presenter(answer: false)
        #expect(await AppsStoreChange(kind: .remove, app: "manaflow-ai/standup").send(through: store(owner, presenter)) == .declined)
        #expect(owner.calls.isEmpty)
        #expect(presenter.shown.first?.kind == .uninstall)
    }

    @Test func anUnknownAppAndARefusalAreReported() async {
        let owner = Owner(), presenter = Presenter(answer: true)
        owner.error = PageError(code: "cmux.operation.failed", message: "no such app", details: ["code": "apps.unknown"])
        #expect(await AppsStoreChange(kind: .install, app: "acme/none").send(through: store(owner, presenter)) == .unknownApp)
        owner.error = PageError(code: "cmux.operation.failed", message: "acme/x does not deploy to team-vm",
                                details: ["code": "deploy.target_not_allowed"])
        #expect(await AppsStoreChange(kind: .install, app: "acme/x", deploy: "team-vm:t").send(through: store(owner, presenter))
            == .refused(code: "deploy.target_not_allowed", message: "acme/x does not deploy to team-vm"))
    }

    @Test func nativeUpdateKeepsItsWireParamsAndReportsAnUnknownAppAsARefusal() async throws {
        let owner = Owner(), presenter = Presenter(answer: false)
        let provider = store(owner, presenter)
        let app = " acme/tool "
        #expect(await AppsStoreChange.update(app, through: provider) == .declined)
        #expect(presenter.shown.first?.kind == .update)
        #expect(owner.calls.isEmpty)

        presenter.answer = true
        owner.error = PageError(code: "cmux.operation.failed", message: "no such app", details: ["code": "apps.unknown"])
        #expect(await AppsStoreChange.update(app, through: provider) == .refused(code: "apps.unknown", message: "no such app"))
        let call = try #require(owner.calls.first)
        #expect(call.op == "cmux.apps.update")
        #expect(call.context.origin == "user" && call.context.confirmed)
        #expect(call.params["app"]?.stringValue == app)
        #expect(call.params["idempotency_key"]?.stringValue?.hasPrefix("apps-store-change.") == true)
        #expect(call.params["deploy"] == nil && call.params["grant_optional"] == nil)
    }

    @Test func aRemovalNeverCarriesADeploy() {
        let change = AppsStoreChange(kind: .remove, app: "a/b", deploy: "self-hosted:h")
        #expect(change.deploy == nil && change.op == "cmux.apps.uninstall")
        #expect(change.params["deploy"] == nil && change.params["grant_optional"] == nil)
    }

    /// The App Store page (Leo, 2026-11-16: "if i click install it should just install"): a plain
    /// Install click shows no card and goes out on the click's own gesture, unconfirmed; an install
    /// that allows the optional scopes or deploys a server still shows the card, and the CLI,
    /// palette and MCP path (not the page) always does.
    @Test func thePagesInstallClickInstallsWithNoCard() async throws {
        let owner = Owner(), presenter = Presenter(answer: true)
        let page = ConfirmingPageProvider(inner: owner, presenter: presenter, unconfirmed: { AppsPageConfirmations().unconfirmed($0, params: $1) }) { op, params in
            AppsPageConfirmations().confirmation(op: op, params: params, detail: ["name": "Standup", "scopes": [], "one_click": true], fromPage: true)
        }
        let click = PageCallContext(page: "cmux.apps", userGesture: true, gestureEvent: 1)
        _ = try await page.call("cmux.apps.install", params: ["app": "acme/tool", "grant_optional": false, "scopes_digest": "stale"], context: click)
        #expect(presenter.shown.isEmpty, "no second card after the Install click")
        let call = try #require(owner.calls.first)
        #expect(!call.context.confirmed && call.context.userGesture, "it rides the click, not a sheet")
        #expect(call.params["scopes_digest"] == nil, "only a sheet binds a digest: one click gets the tier defaults")
        #expect(call.params["app"]?.stringValue == "acme/tool")

        _ = try await page.call("cmux.apps.install", params: ["app": "acme/tool", "grant_optional": true], context: click)
        _ = try await page.call("cmux.apps.install", params: ["app": "acme/tool", "deploy": ["target": "cloud-vm:m1"]], context: click)
        #expect(presenter.shown.map(\.kind) == [.install, .install], "optional scopes and a deploy still ask")

        let outside = AppsPageConfirmations().confirmation(op: "cmux.apps.install", params: ["app": "acme/tool"], detail: nil)
        #expect(outside?.kind == .install, "the CLI, palette and MCP install keeps its card")
        #expect(AppsPageConfirmations().needsDetail("cmux.apps.install", params: ["app": "acme/tool"], fromPage: true),
                "the page reads the listing to know whether one click may install it")
    }

    /// No grant without disclosure (Lawrence, 2026-12-03): the page's Install click installs at once only an app
    /// whose card grants nothing past the tier defaults (the daemon's `one_click`). An app that asks for more (a
    /// write scope, a network host) gets the native consent sheet, which lists those scopes, and only the sheet's
    /// Install grants them (the sheet binds the card's digest). A listing without the mark (a daemon from before
    /// it, or none read) asks too (base red: every page click installed with no sheet).
    @Test func thePagesInstallClickShowsTheSheetForAnAppThatAsksForMoreThanReadScopes() async throws {
        let weather: JSONValue = [
            "name": "Weather", "one_click": false, "scopes_digest": "d1",
            "scopes": [["scope": "net:api.open-meteo.com", "reason": "Forecasts", "risk": "sensitive", "optional": false,
                        "granted_on_install": true]],
        ]
        let owner = Owner(), presenter = Presenter(answer: true)
        let page = ConfirmingPageProvider(inner: owner, presenter: presenter) { op, params in
            AppsPageConfirmations().confirmation(op: op, params: params, detail: weather, fromPage: true)
        }
        let click = PageCallContext(page: "cmux.apps", userGesture: true, gestureEvent: 1)
        _ = try await page.call("cmux.apps.install", params: ["app": "acme/weather", "grant_optional": false], context: click)
        #expect(presenter.shown.map(\.kind) == [.install], "the sheet lists the network host before anything is granted")
        #expect(presenter.shown.first?.scopes.map(\.scope) == ["net:api.open-meteo.com"])
        let call = try #require(owner.calls.first)
        #expect(call.context.confirmed, "only the sheet's Install grants it")
        #expect(call.params["scopes_digest"]?.stringValue == "d1", "the sheet binds the scopes it listed")

        let unmarked = AppsPageConfirmations().confirmation(op: "cmux.apps.install", params: ["app": "acme/tool"],
                                                            detail: ["name": "Tool", "scopes": []], fromPage: true)
        #expect(unmarked?.kind == .install, "a listing without one_click asks")
        let unread = AppsPageConfirmations().confirmation(op: "cmux.apps.install", params: ["app": "acme/tool"], detail: nil, fromPage: true)
        #expect(unread?.kind == .install, "no listing read: the sheet asks")
    }
}
