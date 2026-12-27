import CmuxNextPageContract

/// The tab's empty state (diff-host.md "Empty state"): no repository yet, or a restored tab whose
/// repository, machine or chat patch is gone (#76283). The `{pick: true}` config says which in
/// `lost` (webviews/src/viewer-empty/ops.ts `DiffLostTab`), so the page says why above its recents
/// instead of a bare "Open a repository".
extension DiffPageProvider {
    /// The tab shows the empty state (no repository yet).
    public var isPicking: Bool { ready == nil && !isClosed }

    /// The empty state's config. `gone` from the grant `failed`: a restored tab's read found what it
    /// showed missing; it shows the empty state from then on, unless a newer open replaced that grant.
    func pickConfig(lost gone: DiffTabLost? = nil, from failed: Task<DiffTabReady, any Error>? = nil) async -> JSONValue {
        if let gone, let failed, ready == failed {
            ready = nil
            lost = gone
        }
        var pick: [String: JSONValue] = ["pick": true]
        if let lost { pick["lost"] = lost.json }
        return await withStores(.object(pick))
    }

    /// A remote tab's config without Hide white space (its session host cannot leave it out).
    static func withoutRemoteWhitespace(_ config: JSONValue) -> JSONValue {
        guard case .object(var members) = config, case .object(var payload)? = members["payload"],
              let capabilities = payload["sessionCapabilities"]?.arrayValue else { return config }
        payload["sessionCapabilities"] = .array(capabilities.filter { $0.stringValue != "session.ignoreWhitespace" })
        members["payload"] = .object(payload)
        return .object(members)
    }
}
