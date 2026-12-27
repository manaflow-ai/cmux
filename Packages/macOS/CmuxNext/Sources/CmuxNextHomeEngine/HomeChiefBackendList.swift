package import CmuxNextPageContract
import Foundation

/// Settings > Chief's Backend menu, for the popover's Harness row: the same rows, names, filter and
/// order. Ports of webviews `chiefEditing.ts` `parseBackends` (over `routerKinds.ts`
/// `isPickerHarness`, the model picker's rule), `chiefNames.ts` `chiefBackendDisplayName` and
/// `ChiefBackendPicker.tsx` (the options and the selected one). A change there changes here too;
/// `chiefBackendList.fixture.json`, which both test suites read, catches one that does not.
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
        "github-copilot": "GitHub Copilot", "openrouter": "OpenRouter", "ollama": "Ollama",
        "unii": "UniiChat", "antigravity": "Antigravity",
    ]

    /// `_acpmux/harnesses` as Backend rows: its default first, then by id. Every harness the model
    /// picker lists (not a terminal, model router or `pickerHidden`), less what a Chief cannot run
    /// on: hidden ids, a Chief harness, an unpickable profile. No Settings > Models filter: the
    /// person's own harnesses (claude-sr2, muse-code, unii) show as in the model picker (#79893). `fallbackName` names an id the catalog does not.
    /// `particleOpen`: Particle's release gate (`particleInferenceRelease`); closed, no harness that runs Particle's
    /// inference is listed (``isParticle(_:_:)``, webviews `experiments/particleGate.ts`).
    package static func parse(_ answer: JSONValue, particleOpen: Bool, fallbackName: (String) -> String = { $0 }) -> [Backend] {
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
            if !particleOpen, isParticle(id, entry) { return nil }
            let unavailable = entry["unavailable"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
            return Backend(id: id, name: displayName(id, given: entry["displayName"]?.stringValue, fallback: fallbackName),
                           unavailable: unavailable)
        }
    }

    /// Whether harness row `entry` (named `id`) runs Particle's inference: acpmux's `particle` mark
    /// (`byo_endpoint::is_particle`), else an id or family named for Particle (`particle`, `particle-2`), as a row from an
    /// older daemon says nothing. Port of webviews `experiments/particleGate.ts` `isParticle`.
    package static func isParticle(_ id: String, _ entry: JSONValue) -> Bool {
        if entry["particle"]?.boolValue == true { return true }
        let named = { (value: String?) -> Bool in
            guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return false }
            return value == "particle" || value.hasPrefix("particle-")
        }
        return named(id) || named(entry["family"]?.stringValue)
    }

    /// A backend's name: the profile's own when it is not the id, else the catalog's, else `fallback`.
    package static func displayName(_ id: String, given: String? = nil, fallback: (String) -> String = { $0 }) -> String {
        let trimmed = given?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let trimmed, !trimmed.isEmpty, trimmed.lowercased() != normalized { return trimmed }
        return names[normalized] ?? fallback(id)
    }

    /// The menu's rows and the one it selects. Unavailable rows go (the record's own stays); with
    /// none left, every row. The record's harness stays a choice even when acpmux does not list it.
    /// With no harness chosen ("default"), Claude Code is selected, else the first row.
    package static func options(_ list: [Backend], harness: String?) -> (rows: [Backend], selected: String) {
        let active = harness.flatMap { $0.isEmpty || $0 == "default" ? nil : $0 } ?? ""
        let available = list.filter { $0.unavailable == nil || $0.id == active }
        let base = !available.isEmpty ? available : list
        let rows = !active.isEmpty && !base.contains(where: { $0.id == active })
            ? base + [Backend(id: active, name: displayName(active, fallback: { _ in active.chiefHarnessName }))]
            : base
        let selected = !active.isEmpty ? active
            : rows.first(where: { $0.id == defaultBackend })?.id ?? rows.first?.id ?? defaultBackend
        return (rows, selected)
    }
}
