import Foundation

extension DaemonLanePolicy {
    /// A sidebar document workspace item (policy.rs `document_item_parts`):
    /// `itm_w_<36-character session uuid>_ws_<1-64 lowercase hex>`.
    static func documentWorkspaceItem(_ id: String) -> Bool {
        guard id.hasPrefix("itm_w_") else { return false }
        let parts = id.dropFirst(6).components(separatedBy: "_ws_")
        guard parts.count == 2, let session = parts.first?.utf8, let workspace = parts.last?.utf8 else { return false }
        let lowerHex: (UInt8) -> Bool = { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }
        return session.count == 36 && session.allSatisfy { $0 == 0x2D || lowerHex($0) }
            && (1...64).contains(workspace.count) && workspace.allSatisfy(lowerHex)
    }
}
