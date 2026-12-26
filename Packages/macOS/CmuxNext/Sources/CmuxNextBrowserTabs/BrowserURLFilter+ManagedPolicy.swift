import CmuxNextBrowser
import CmuxNextSettings

extension BrowserURLFilter {
    /// Pure: the managed policy's `URLBlocklist` and `URLAllowlist` (forced values only).
    init(managedPolicy policy: [String: JSONValue]) {
        func strings(_ key: String) -> [String] {
            guard case .array(let items) = policy[key] else { return [] }
            return items.compactMap(\.stringValue)
        }
        self.init(blocklist: strings("URLBlocklist"), allowlist: strings("URLAllowlist"))
    }
}

extension BrowserOriginPolicy {
    /// Pure: the page locks a profile forces. An allowlist of the wrong type allows no page, as in
    /// classic; the two `BrowserAllow…` keys act only when `false`.
    init(managedPolicy policy: [String: JSONValue], browserOff: Bool) {
        let allowlist: [String]? = switch policy["BrowserURLAllowlist"] {
        case nil: nil
        case .array(let items)?: items.compactMap(\.stringValue)
        case let value?: value.stringValue.map { [$0] } ?? []
        }
        self.init(allowlist: allowlist, allowsLocalhost: policy["BrowserAllowLocalhost"] != .bool(false),
                  allowsLocalFiles: policy["BrowserAllowLocalFiles"] != .bool(false), browserOff: browserOff)
    }
}
