import CmuxNextPages
import CmuxNextSettings
import Testing

/// The install and update card lists what the install grants, no more: a listing row the daemon
/// marks `granted_on_install: false` (a restricted scope an unverified app never holds, an elevated
/// one with its own sheet) is left off, so a `cmux ext dev` app's card never names a scope the app
/// will not hold (base red: the card named every scope the manifest asked for).
struct AppsPageCardScopesTests {
    private let detail: JSONValue = [
        "name": "Power mode",
        "scopes": [
            ["scope": "terminal_typing:read", "reason": "Hear how many keys you type", "risk": "sensitive", "optional": false, "granted_on_install": true],
            ["scope": "effect:write", "reason": "Show sparks at your cursor", "risk": "standard", "optional": false, "granted_on_install": true],
            ["scope": "fs:write", "reason": "Write files", "risk": "restricted", "optional": false, "granted_on_install": false],
            ["scope": "terminal:backend", "reason": "Run terminals", "risk": "elevated", "optional": true, "granted_on_install": false],
        ],
    ]

    private func listed(_ op: String, _ params: JSONValue, _ detail: JSONValue) -> [String]? {
        AppsPageConfirmations().confirmation(op: op, params: params, detail: detail)?.scopes.map(\.scope)
    }

    @Test func installAndUpdateCardsListOnlyTheScopesTheInstallGrants() {
        let granted = ["terminal_typing:read", "effect:write"]
        #expect(listed("cmux.apps.install", ["app": "local/power-mode"], detail) == granted)
        #expect(listed("cmux.apps.install", ["app": "local/power-mode", "grant_optional": true], detail) == granted,
                "an elevated optional scope keeps its own sheet")
        #expect(listed("cmux.apps.update", ["app": "local/power-mode"], detail) == granted)
    }

    @Test func aRowWithoutTheMarkIsListedAsBefore() {
        let older: JSONValue = ["name": "Weather", "scopes": [["scope": "net:api.open-meteo.com", "reason": "Forecasts", "risk": "sensitive"]]]
        #expect(listed("cmux.apps.install", ["app": "acme/weather"], older) == ["net:api.open-meteo.com"])
    }
}
