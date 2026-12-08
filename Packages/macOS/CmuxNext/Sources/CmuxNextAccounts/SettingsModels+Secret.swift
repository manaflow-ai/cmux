import CmuxNextSettings

extension SettingsModels {
    /// What a pasted key or token is, from cmux-config's `models.secret`: `clean` is SECRET with every
    /// space, line break and invisible space a copy added taken out (a terminal that wrapped a token still
    /// gives the one token it printed); `oneWord`, `apiKey` and `claudeToken` read `clean`.
    struct SecretFacts {
        let clean: String
        let oneWord: Bool
        let apiKey: Bool
        let claudeToken: Bool
        let providerKnown: Bool
    }

    nonisolated static func secret(_ secret: String, provider: String? = nil) -> SecretFacts {
        var request: [String: JSONValue] = ["secret": .string(secret)]
        if let provider { request["provider"] = .string(provider) }
        let reply = SettingsRust.answer("models.secret", .object(request))
        return SecretFacts(clean: reply["clean"]?.stringValue ?? "", oneWord: reply["oneWord"]?.boolValue ?? false,
                           apiKey: reply["apiKey"]?.boolValue ?? false, claudeToken: reply["claudeToken"]?.boolValue ?? false,
                           providerKnown: reply["providerKnown"]?.boolValue ?? false)
    }

    /// Whether PROVIDER is one the page offers API keys for.
    nonisolated static func isKnownProvider(_ provider: String) -> Bool { secret("", provider: provider).providerKnown }

    /// SECRET as given is one word (nothing for `clean` to take out): a typed code or key.
    nonisolated static func isOneWord(_ secret: String) -> Bool {
        let facts = Self.secret(secret)
        return facts.oneWord && facts.clean == secret
    }
}
