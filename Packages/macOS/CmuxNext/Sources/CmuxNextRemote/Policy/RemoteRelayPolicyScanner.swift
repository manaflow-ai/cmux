import Foundation

/// Constructable zero-allocation UTF-8 fast-path scanner for `RemoteRelayPolicy`.
struct RemoteRelayPolicyScanner: Sendable {
    static let shared = RemoteRelayPolicyScanner()

    init() {}

    func decide(allowed: Set<String>, method: String, params: [String: RelayValue],
                owned: RemoteRelayPolicy.Ownership) -> RemoteRelayPolicy.Decision {
        guard allowed.contains(method) else { return .deny(.notAllowlisted(method)) }
        var minCommandKey: String?
        for key in params.keys where RemoteRelayPolicy.commandParams.contains(key) {
            if let current = minCommandKey { if key < current { minCommandKey = key } } else { minCommandKey = key }
        }
        if let minCommandKey { return .deny(.commandParam(minCommandKey)) }
        var bestKey: String?
        var bestID: String?
        for (key, value) in params {
            if let currentBest = bestKey, key >= currentBest { continue }
            guard let kind = idKind(key) else { continue }
            let owners: Set<String> = switch kind {
            case .workspace: owned.workspaces
            case .surface: owned.surfaces
            case .tab: owned.tabs
            }
            if let missingID = firstMissingID(in: value, owned: owners) {
                bestKey = key
                bestID = missingID
            }
        }
        if let bestKey, let bestID { return .deny(.unownedTarget(bestKey, bestID)) }
        return .allow
    }

    private func firstMissingID(in value: RelayValue, owned: Set<String>) -> String? {
        switch value {
        case .string(let text):
            return owned.contains(text) ? nil : text
        case .array(let items):
            for item in items {
                if let missingID = firstMissingID(in: item, owned: owned) { return missingID }
            }
            return nil
        case .number(let number):
            let text = String(number)
            return owned.contains(text) ? nil : text
        default:
            return nil
        }
    }

    func remoteBrowserURL(_ text: String?) -> URL? {
        guard let text else { return nil }
        let utf8Scanner = RemoteUTF8Scanner.shared
        let trimmed = utf8Scanner.trimASCIIWhitespacesAndNewlines(text)
        guard !trimmed.isEmpty else { return nil }
        if utf8Scanner.hasASCIICaseInsensitivePrefix(trimmed, "https:") || utf8Scanner.hasASCIICaseInsensitivePrefix(trimmed, "http:") {
            guard let url = URL(string: trimmed), url.host?.isEmpty == false else { return nil }
            return url
        }
        if utf8Scanner.hasASCIICaseInsensitivePrefix(trimmed, "about:") {
            guard trimmed.utf8.count == 11, utf8Scanner.equalsASCIICaseInsensitive(trimmed, "about:blank"),
                  let url = URL(string: trimmed) else { return nil }
            return url
        }
        return nil
    }

    func idKind(_ key: String) -> RemoteRelayPolicy.IDKind? {
        let fast: RemoteRelayPolicy.IDKind?? = key.utf8.withContiguousStorageIfAvailable { buf -> RemoteRelayPolicy.IDKind?? in
            let count = buf.count
            for k in 0..<count where buf[k] >= 0x80 { return nil }
            let baseLen: Int
            if count >= 4 && hasSuffixCI(buf, 0, count, "_ids") {
                baseLen = count - 4
            } else if count >= 3 && hasSuffixCI(buf, 0, count, "_id") {
                baseLen = count - 3
            } else {
                return Optional<RemoteRelayPolicy.IDKind?>.some(nil)
            }
            if matchesOrUnderscoreSuffixCI(buf, baseLen, "workspace") { return Optional<RemoteRelayPolicy.IDKind?>.some(.workspace) }
            if matchesOrUnderscoreSuffixCI(buf, baseLen, "surface") || matchesOrUnderscoreSuffixCI(buf, baseLen, "terminal") {
                return Optional<RemoteRelayPolicy.IDKind?>.some(.surface)
            }
            if matchesOrUnderscoreSuffixCI(buf, baseLen, "tab") || matchesOrUnderscoreSuffixCI(buf, baseLen, "pane") {
                return Optional<RemoteRelayPolicy.IDKind?>.some(.tab)
            }
            return Optional<RemoteRelayPolicy.IDKind?>.some(nil)
        }.flatMap { $0 }
        if let fast { return fast }
        let lower = key.lowercased()
        let base = lower.hasSuffix("_ids") ? String(lower.dropLast(4)) : lower.hasSuffix("_id") ? String(lower.dropLast(3)) : nil
        guard let base else { return nil }
        if base == "workspace" || base.hasSuffix("_workspace") { return .workspace }
        if base == "surface" || base.hasSuffix("_surface") || base == "terminal" || base.hasSuffix("_terminal") { return .surface }
        if base == "tab" || base.hasSuffix("_tab") || base == "pane" || base.hasSuffix("_pane") { return .tab }
        return nil
    }

    func isNeverAllowed(_ method: String) -> Bool {
        let utf8Scanner = RemoteUTF8Scanner.shared
        let fast: Bool? = method.utf8.withContiguousStorageIfAvailable { buf -> Bool? in
            let count = buf.count
            for k in 0..<count where buf[k] >= 0x80 { return nil }
            var hasNoun = false
            var hasVerb = false
            var i = 0
            while i < count {
                while i < count && !utf8Scanner.isASCIILetter(buf[i]) { i += 1 }
                if i >= count { break }
                let start = i
                while i < count && utf8Scanner.isASCIILetter(buf[i]) { i += 1 }
                let len = i - start
                if isNeverAllowedWord(buf, start, len) { return true }
                if !hasNoun && isSpawningNoun(buf, start, len) { hasNoun = true }
                if !hasVerb && isSpawningVerb(buf, start, len) { hasVerb = true }
                if hasNoun && hasVerb { return true }
            }
            return false
        }.flatMap { $0 }
        if let fast { return fast }
        let words = Set(method.lowercased().split { !$0.isLetter }.map(String.init))
        if !words.isDisjoint(with: RemoteRelayPolicy.neverAllowedWords) { return true }
        return !words.isDisjoint(with: RemoteRelayPolicy.spawningNouns) && !words.isDisjoint(with: RemoteRelayPolicy.spawningVerbs)
    }

    private func isNeverAllowedWord(_ buf: UnsafeBufferPointer<UInt8>, _ start: Int, _ len: Int) -> Bool {
        switch len {
        case 3:
            return eqCI(buf, start, "key") || eqCI(buf, start, "run") || eqCI(buf, start, "url")
        case 4:
            return eqCI(buf, start, "send") || eqCI(buf, start, "text") || eqCI(buf, start, "keys")
                || eqCI(buf, start, "eval") || eqCI(buf, start, "exec") || eqCI(buf, start, "link")
        case 5:
            return eqCI(buf, start, "input") || eqCI(buf, start, "paste") || eqCI(buf, start, "spawn") || eqCI(buf, start, "debug")
        case 6:
            return eqCI(buf, start, "script") || eqCI(buf, start, "resume") || eqCI(buf, start, "launch")
        case 7:
            return eqCI(buf, start, "respawn") || eqCI(buf, start, "command")
        case 8:
            return eqCI(buf, start, "navigate")
        default:
            return false
        }
    }

    private func isSpawningNoun(_ buf: UnsafeBufferPointer<UInt8>, _ start: Int, _ len: Int) -> Bool {
        switch len {
        case 3: return eqCI(buf, start, "tab")
        case 4: return eqCI(buf, start, "pane")
        case 6: return eqCI(buf, start, "window") || eqCI(buf, start, "screen") || eqCI(buf, start, "column")
        case 7: return eqCI(buf, start, "surface") || eqCI(buf, start, "browser")
        case 8: return eqCI(buf, start, "terminal")
        case 9: return eqCI(buf, start, "workspace")
        case 11: return eqCI(buf, start, "remotelayer")
        default: return false
        }
    }

    private func isSpawningVerb(_ buf: UnsafeBufferPointer<UInt8>, _ start: Int, _ len: Int) -> Bool {
        switch len {
        case 3: return eqCI(buf, start, "new")
        case 4: return eqCI(buf, start, "open") || eqCI(buf, start, "fork") || eqCI(buf, start, "move")
        case 5: return eqCI(buf, start, "split")
        case 6: return eqCI(buf, start, "create") || eqCI(buf, start, "reopen")
        case 9: return eqCI(buf, start, "duplicate")
        default: return false
        }
    }

    @inline(__always)
    private func eqCI(_ buf: UnsafeBufferPointer<UInt8>, _ start: Int, _ lower: StaticString) -> Bool {
        let len = lower.utf8CodeUnitCount
        let p = lower.utf8Start
        let utf8Scanner = RemoteUTF8Scanner.shared
        for k in 0..<len where utf8Scanner.asciiLower(buf[start + k]) != p[k] { return false }
        return true
    }

    @inline(__always)
    private func hasSuffixCI(_ buf: UnsafeBufferPointer<UInt8>, _ lo: Int, _ hi: Int, _ lower: StaticString) -> Bool {
        let len = lower.utf8CodeUnitCount
        guard hi - lo >= len else { return false }
        return eqCI(buf, hi - len, lower)
    }

    @inline(__always)
    private func matchesOrUnderscoreSuffixCI(_ buf: UnsafeBufferPointer<UInt8>, _ baseLen: Int, _ lower: StaticString) -> Bool {
        let len = lower.utf8CodeUnitCount
        if baseLen == len { return eqCI(buf, 0, lower) }
        if baseLen > len && buf[baseLen - len - 1] == 0x5F { return eqCI(buf, baseLen - len, lower) }
        return false
    }
}
