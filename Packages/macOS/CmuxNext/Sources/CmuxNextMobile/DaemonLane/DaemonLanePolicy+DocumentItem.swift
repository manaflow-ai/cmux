extension DaemonLanePolicy {
    /// `itm_w_<session uuid>_ws_<hex>` (policy.rs `document_item_parts`): a lowercase
    /// 36-character session uuid and 1 to 64 lowercase hex digits.
    static func documentWorkspaceItem(_ id: String) -> Bool {
        guard id.hasPrefix("itm_w_") else { return false }
        let rest = id.utf8.dropFirst(6)
        let session = rest.prefix(36)
        let tail = rest.dropFirst(36)
        guard session.count == 36, tail.starts(with: "_ws_".utf8) else { return false }
        let workspace = tail.dropFirst(4)
        let lowerHex: (UInt8) -> Bool = { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }
        return session.allSatisfy { $0 == 0x2D || lowerHex($0) }
            && (1...64).contains(workspace.count) && workspace.allSatisfy(lowerHex)
    }
}
