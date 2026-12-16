import Foundation

/// The context window in use (`usage_update`), as the ACP web UI's meter shows it.
public struct ContextUsage: Hashable, Sendable {
    public var used: Int
    public var size: Int

    public init(used: Int, size: Int) {
        self.used = used
        self.size = size
    }

    /// 0...1 (0 when the size is unknown).
    public var fraction: Double {
        guard size > 0 else { return 0 }
        return min(1, max(0, Double(used) / Double(size)))
    }

    /// Whole percent used, e.g. 24.
    public var percent: Int { Int((fraction * 100).rounded()) }

    /// Nearly full: the ring turns to the warning tint (80 % and up).
    public var isNearlyFull: Bool { fraction >= 0.8 }

    /// "48K of 200K tokens", from the AgentChat catalog: it was an English String, so a German phone read
    /// "48K of 200K tokens" in the meter's popover and heard it from VoiceOver.
    public var tokensLabel: String {
        let usedText = Self.compact(used), sizeText = Self.compact(size)
        return String(localized: "mobile.agentChat.context.tokens", defaultValue: "\(usedText) of \(sizeText) tokens", bundle: .module)
    }

    /// Rounded first, then the unit and decimals picked from the rounded value: picking them on the raw
    /// value printed 9,960 as "10.0K" and 999,600 as "1000K".
    static func compact(_ value: Int) -> String {
        guard value >= 1_000 else { return "\(value)" }
        let k = Double(value) / 1_000
        let shownK = k < 10 ? (k * 10).rounded() / 10 : k.rounded()
        if shownK < 1_000 {
            return shownK < 10 && shownK.rounded() != shownK ? String(format: "%.1fK", shownK) : "\(Int(shownK))K"
        }
        let m = ((Double(value) / 1_000_000) * 10).rounded() / 10
        return m.rounded() == m ? "\(Int(m))M" : String(format: "%.1fM", m)
    }
}

extension AgentChatStore {
    /// The meter's reading, once the agent reported one.
    public var contextUsage: ContextUsage? {
        guard let usage, usage.size > 0 else { return nil }
        return ContextUsage(used: usage.used, size: usage.size)
    }
}
