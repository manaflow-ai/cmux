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
        guard let map = answer["harnesses"]?.objectValue, !map.isEmpty else { return [] }
        let first = answer["defaultHarness"]?.stringValue
        var filtered: [Backend] = []
        filtered.reserveCapacity(map.count)
        for (id, entry) in map {
            let loweredID = fastLowercase(id)
            let kind = entry["kind"]?.stringValue
            if hidden.contains(loweredID) || kind == "terminal" || kind == "cmux-router" || kind == "local-coderouter" { continue }
            // A Chief harness under another id: the brain refuses it as a Chief's engine (`harness_gate`).
            if entry["family"]?.stringValue == "chief" { continue }
            if entry["pickable"]?.boolValue == false || entry["pickerHidden"]?.boolValue == true { continue }
            if !particleOpen, isParticle(id, entry) { continue }
            let unavailable: String?
            if let raw = entry["unavailable"]?.stringValue, !raw.isEmpty {
                unavailable = raw
            } else {
                unavailable = nil
            }
            filtered.append(Backend(
                id: id,
                name: displayName(id, given: entry["displayName"]?.stringValue, fallback: fallbackName),
                unavailable: unavailable
            ))
        }
        if filtered.count > 1 {
            filtered.sort { lhs, rhs in
                if lhs.id == first { return true }
                if rhs.id == first { return false }
                return lhs.id < rhs.id
            }
        }
        return filtered
    }

    /// Whether harness row `entry` (named `id`) runs Particle's inference: acpmux's `particle` mark
    /// (`byo_endpoint::is_particle`), else an id or family named for Particle (`particle`, `particle-2`), as a row from an
    /// older daemon says nothing. Port of webviews `experiments/particleGate.ts` `isParticle`.
    package static func isParticle(_ id: String, _ entry: JSONValue) -> Bool {
        if entry["particle"]?.boolValue == true { return true }
        return isParticleNamed(id) || (entry["family"]?.stringValue.map(isParticleNamed) ?? false)
    }

    private static func isParticleNamed(_ value: String) -> Bool {
        let normalized = fastTrimAndLowercase(value)
        return normalized == "particle" || normalized.hasPrefix("particle-")
    }

    /// A backend's name: the profile's own when it is not the id, else the catalog's, else `fallback`.
    package static func displayName(_ id: String, given: String? = nil, fallback: (String) -> String = { $0 }) -> String {
        let normalized = fastTrimAndLowercase(id)
        if let given {
            let trimmed = fastTrim(given)
            if !trimmed.isEmpty, fastLowercase(trimmed) != normalized { return trimmed }
        }
        return names[normalized] ?? fallback(id)
    }

    /// The menu's rows and the one it selects. Unavailable rows go (the record's own stays); with
    /// none left, every row. The record's harness stays a choice even when acpmux does not list it.
    /// With no harness chosen ("default"), Claude Code is selected, else the first row.
    package static func options(_ list: [Backend], harness: String?) -> (rows: [Backend], selected: String) {
        let active: String
        if let harness, !harness.isEmpty, harness != "default" {
            active = harness
        } else {
            active = ""
        }
        var available: [Backend] = []
        available.reserveCapacity(list.count + (active.isEmpty ? 0 : 1))
        var hasActive = false
        var hasDefault = false
        for item in list {
            if item.unavailable == nil || item.id == active {
                available.append(item)
                if item.id == active { hasActive = true }
                if item.id == defaultBackend { hasDefault = true }
            }
        }
        var rows: [Backend]
        if !available.isEmpty {
            rows = available
        } else {
            rows = list
            hasActive = !active.isEmpty && list.contains { $0.id == active }
            hasDefault = list.contains { $0.id == defaultBackend }
        }
        if !active.isEmpty, !hasActive {
            rows.append(Backend(id: active, name: displayName(active, fallback: { _ in active.chiefHarnessName })))
        }
        let selected: String
        if !active.isEmpty {
            selected = active
        } else if hasDefault {
            selected = defaultBackend
        } else {
            selected = rows.first?.id ?? defaultBackend
        }
        return (rows, selected)
    }

    @inline(__always)
    private static func isASCIIWhitespace(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x0B || b == 0x0C
    }

    /// Zero-allocation lowercase for already-lowercase ASCII strings (the common case for harness ids).
    private static func fastLowercase(_ value: String) -> String {
        var copy = value
        let result: String? = copy.withUTF8 { buf in
            var hasUpper = false
            for i in 0..<buf.count {
                let b = buf[i]
                if b >= 0x80 { return nil }
                if b >= 0x41, b <= 0x5A { hasUpper = true }
            }
            if !hasUpper { return value }
            return String(unsafeUninitializedCapacity: buf.count) { out in
                for i in 0..<buf.count {
                    let b = buf[i]
                    out[i] = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
                }
                return buf.count
            }
        }
        return result ?? value.lowercased()
    }

    /// Zero-allocation trim for already-trimmed ASCII strings; falls back to Foundation for non-ASCII edges.
    private static func fastTrim(_ value: String) -> String {
        var copy = value
        let result: String? = copy.withUTF8 { buf in
            let count = buf.count
            if count == 0 { return value }
            var start = 0
            while start < count, isASCIIWhitespace(buf[start]) { start += 1 }
            if start < count, buf[start] >= 0x80 { return nil }
            var end = count
            while end > start, isASCIIWhitespace(buf[end - 1]) { end -= 1 }
            if end > start, buf[end - 1] >= 0x80 { return nil }
            if start == 0 && end == count { return value }
            let len = end - start
            return String(unsafeUninitializedCapacity: len) { out in
                for i in 0..<len { out[i] = buf[start + i] }
                return len
            }
        }
        return result ?? value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Combined trim + lowercase without intermediate `String` or `NSCharacterSet` bridge for ASCII strings.
    private static func fastTrimAndLowercase(_ value: String) -> String {
        var copy = value
        let result: String? = copy.withUTF8 { buf in
            let count = buf.count
            if count == 0 { return value }
            var start = 0
            while start < count, isASCIIWhitespace(buf[start]) { start += 1 }
            var end = count
            while end > start, isASCIIWhitespace(buf[end - 1]) { end -= 1 }
            var hasUpper = false
            for i in start..<end {
                let b = buf[i]
                if b >= 0x80 { return nil }
                if b >= 0x41, b <= 0x5A { hasUpper = true }
            }
            if start == 0 && end == count && !hasUpper { return value }
            let len = end - start
            return String(unsafeUninitializedCapacity: len) { out in
                for i in 0..<len {
                    let b = buf[start + i]
                    out[i] = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
                }
                return len
            }
        }
        return result ?? value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
