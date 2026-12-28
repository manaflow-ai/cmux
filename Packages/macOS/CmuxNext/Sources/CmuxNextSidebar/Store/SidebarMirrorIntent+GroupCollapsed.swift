import CmuxNextCompat
import Foundation

extension SidebarMirrorIntent {
    private static let groupCollapsePrefix = Array(#"[{"op":"group.update","id":"#.utf8)
    private static let groupCollapseTrueSuffix = Array(#","patch":{"collapsed":true}}]"#.utf8)
    private static let groupCollapseFalseSuffix = Array(#","patch":{"collapsed":false}}]"#.utf8)

    /// `group.update` op setting `collapsed` on `itemID`, built directly into one UTF-8 buffer.
    public static func groupCollapsed(itemID: String, collapsed: Bool, key: String) -> SidebarMirrorIntent {
        let suffix = collapsed ? groupCollapseTrueSuffix : groupCollapseFalseSuffix
        var bytes: [UInt8] = []
        bytes.reserveCapacity(groupCollapsePrefix.count + itemID.utf8.count + suffix.count + 2)
        bytes.append(contentsOf: groupCollapsePrefix)
        JSONCoders.appendJSONString(itemID, to: &bytes)
        bytes.append(contentsOf: suffix)
        return .apply(Data(bytes), key: key)
    }
}
