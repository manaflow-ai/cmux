package import CmuxNextSettings
import Foundation

/// Settings > Chief's Backend menu, for the popover's Harness row: the same rows, names, filter and
/// order. Ports of webviews `chiefEditing.ts` `parseBackends`, `chiefNames.ts`
/// `chiefBackendDisplayName`, `ChiefBackendPicker.tsx` (the options and the selected one) and
/// `ChiefsCard.tsx` `computeSetupHarnesses`. A change there changes here too.
package nonisolated struct HomeChiefBackendList {
    package nonisolated init() {}
    /// One Backend row: the harness id a pick writes, its name, and why it cannot run now.
    package struct Backend: Equatable, Sendable {
        package var id: String
        package var name: String
        package var unavailable: String?

        package init(id: String, name: String, unavailable: String? = nil) {
            self.id = id
            self.name = name
            self.unavailable = unavailable
        }
    }

    /// The engine a record with no harness (or "default") runs (`DEFAULT_CHIEF_BACKEND`).
    package static let defaultBackend = "claude"

    /// Internal and transport-variant harnesses, never offered as Chief backends (`HIDDEN_CHIEF_BACKENDS`).
    static let hidden: Set<String> = ["chief", "cloud-v2", "cmux", "codex-acp", "codex-app-server", "opencode-v2"]

    /// The bundled model catalog's harness names (web/data/model-catalog/snapshot.json and its provider
    /// harnesses), then `KNOWN_BACKEND_NAMES`.
    static let names: [String: String] = [
        "claude": "Claude Code", "codex": "Codex", "opencode": "OpenCode", "pi": "Pi",
        "vercel-ai-gateway": "Vercel AI Gateway", "gemini": "Gemini CLI", "prime": "Prime Intellect",
        "omp": "oh-my-pi", "grok": "Grok", "cursor": "Cursor", "hermes": "Hermes Agent",
        "deepseek": "DeepSeek", "openclaw": "OpenClaw", "kiro": "Kiro",
        "github-copilot": "GitHub Copilot", "openrouter": "OpenRouter",
        "unii": "UniiChat", "antigravity": "Antigravity",
    ]

    /// Settings > Models providers whose connection sets up a harness (`PROVIDER_TO_HARNESS`).
    static let providerHarness: [String: String] = [
        "anthropic": "claude", "openai": "codex", "google": "gemini", "openrouter": "openrouter", "xai": "grok",
    ]

    /// `_acpmux/harnesses` as Backend rows: its default first, then by id; hidden, terminal,
    /// model-router, Chief and unpickable harnesses left out. `fallbackName` names an id the catalog does not.
    package static func parse(_ answer: JSONValue, fallbackName: (String) -> String = { $0 }) -> [Backend] {
        let map = answer["harnesses"]?.objectValue ?? [:]
        let first = answer["defaultHarness"]?.stringValue
        let ids = map.keys.sorted { lhs, rhs in
            if lhs == first { return true }
            if rhs == first { return false }
            return lhs < rhs
        }
        return ids.compactMap { id in
            let entry = map[id] ?? .null
            let kind = entry["kind"]?.stringValue
            if hidden.contains(id.lowercased()) || kind == "terminal" || kind == "cmux-router" || kind == "local-coderouter" { return nil }
            // A Chief harness under another id: the brain refuses it as a Chief's engine (`harness_gate`).
            if entry["family"]?.stringValue == "chief" { return nil }
            if entry["pickable"]?.boolValue == false || entry["pickerHidden"]?.boolValue == true { return nil }
            let unavailable = entry["unavailable"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
            return Backend(id: id, name: displayName(id, given: entry["displayName"]?.stringValue, fallback: fallbackName),
                           unavailable: unavailable)
        }
    }

    /// A backend's name: the profile's own when it is not the id, else the catalog's, else `fallback`.
    package static func displayName(_ id: String, given: String? = nil, fallback: (String) -> String = { $0 }) -> String {
        let trimmed = given?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let trimmed, !trimmed.isEmpty, trimmed.lowercased() != normalized { return trimmed }
        return names[normalized] ?? fallback(id)
    }

    /// The menu's rows and the one it selects. Unavailable rows go (the record's own stays); with a
    /// non-empty `setUp`, only set-up rows stay (the record's own too); an empty result falls back to
    /// the available rows, then to all. The record's harness stays a choice even when acpmux does not
    /// list it. With no harness chosen ("default"), Claude Code is selected, else the first row.
    package static func options(_ list: [Backend], setUp: Set<String>?, harness: String?) -> (rows: [Backend], selected: String) {
        let active = harness.flatMap { $0.isEmpty || $0 == "default" ? nil : $0 } ?? ""
        let available = list.filter { $0.unavailable == nil || $0.id == active }
        let filtered = if let setUp, !setUp.isEmpty {
            available.filter { setUp.contains($0.id) || $0.id == active }
        } else {
            available
        }
        let base = !filtered.isEmpty ? filtered : !available.isEmpty ? available : list
        let rows = !active.isEmpty && !base.contains(where: { $0.id == active })
            ? base + [Backend(id: active, name: displayName(active, fallback: { _ in active.chiefHarnessName }))]
            : base
        let selected = !active.isEmpty ? active
            : rows.first(where: { $0.id == defaultBackend })?.id ?? rows.first?.id ?? defaultBackend
        return (rows, selected)
    }

    /// The harness ids the person has set up: a signed-in Claude login, an enabled, signed-in model
    /// connection (its families, launch harness, endpoint provider and provider's harness), a
    /// signed-in account, or a harness row that is signed in, or installed and not signed out or
    /// expired. `models` is Settings > Models' state (`ModelsState`), `harnesses` Settings > Agents'
    /// (`HarnessesState`).
    package static func setUp(models: JSONValue?, harnesses: JSONValue?) -> Set<String> {
        var ready = Set<String>()
        if models?["claudeLogin"]?["signedIn"]?.boolValue == true { ready.insert("claude") }
        for connection in models?["personal"]?["connections"]?.arrayValue ?? [] {
            guard connection["enabled"]?.boolValue == true, connection["signedIn"]?.boolValue == true else { continue }
            for family in connection["families"]?.arrayValue ?? [] {
                if let family = family.stringValue { ready.insert(family.lowercased()) }
            }
            if let launch = connection["launchHarness"]?.stringValue, !launch.isEmpty { ready.insert(launch.lowercased()) }
            let provider = connection["provider"]?.stringValue?.lowercased() ?? ""
            if connection["kind"]?.stringValue == "endpoint", !provider.isEmpty { ready.insert(provider) }
            if let mapped = providerHarness[provider] { ready.insert(mapped) }
        }
        for account in harnesses?["accounts"]?.arrayValue ?? [] where account["signedIn"]?.boolValue == true {
            if let family = account["family"]?.stringValue, !family.isEmpty { ready.insert(family.lowercased()) }
        }
        for row in harnesses?["harnesses"]?.arrayValue ?? [] {
            guard let id = row["id"]?.stringValue, row["kind"]?.stringValue != "terminal" else { continue }
            if let problem = row["problem"]?.stringValue, !problem.isEmpty { continue }
            let auth = row["auth"]?.stringValue
            if auth == "signedIn" || (row["version"]?.stringValue?.isEmpty == false && auth != "signedOut" && auth != "expired") {
                ready.insert(id.lowercased())
            }
        }
        return ready
    }
}
