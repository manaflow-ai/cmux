import CmuxNextDevices

extension MacScreenCard {
    /// The card as Rust's `card.*` ops take it.
    var rd: [String: Any] {
        var out: [String: Any] = ["kind": kind]
        if case let .connecting(reconnecting) = self { out["reconnecting"] = reconnecting }
        if let scope { out["scope"] = scope.rawValue }
        if case let .hubRefused(refusal, requested) = self {
            out["refusal"] = refusal.rdName
            out["requested"] = requested.rawValue
            if case let .other(reason?) = refusal { out["otherReason"] = reason }
        }
        if let end = endReason {
            out["end"] = ["removesAccess": end.removesAccess, "canReconnect": end.canReconnect, "failed": end == .failed]
        }
        return out
    }

    /// The case's name, as Rust's `card.*` ops name a card kind and a refusal.
    private var kind: String { rdCaseName(self) }

    /// The scope a request card names.
    var scope: SessionScope? {
        switch self {
        case let .hubRequesting(scope), let .hubWaiting(scope), let .hubDeclined(scope): scope
        default: nil
        }
    }

    /// The end a hub end card says.
    var endReason: MacScreenEndReason? {
        switch self {
        case let .hubRevoked(reason), let .hubEnded(reason): reason
        default: nil
        }
    }
}

extension MacScreenHubRefusal {
    /// The refusal's name in Rust's `card.*` ops.
    var rdName: String { rdCaseName(self) }
}

/// An enum case's name (`.hubRefused(…)` → "hubRefused"): the names Swift's cases and Rust's ops share.
private func rdCaseName(_ value: some Any) -> String {
    Mirror(reflecting: value).children.first?.label ?? String(describing: value)
}
