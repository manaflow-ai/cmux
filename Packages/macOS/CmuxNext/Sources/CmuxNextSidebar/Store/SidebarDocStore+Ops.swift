import CmuxNextCompat
import Foundation

private nonisolated let groupCollapsePrefix = Array(#"[{"op":"group.update","id":"#.utf8)
private nonisolated let groupCollapseTrueSuffix = Array(#","patch":{"collapsed":true}}]"#.utf8)
private nonisolated let groupCollapseFalseSuffix = Array(#","patch":{"collapsed":false}}]"#.utf8)

nonisolated func sidebarGroupCollapsedOpData(itemID: String, collapsed: Bool) -> Data {
    let suffix = collapsed ? groupCollapseTrueSuffix : groupCollapseFalseSuffix
    var bytes: [UInt8] = []
    bytes.reserveCapacity(groupCollapsePrefix.count + itemID.utf8.count + suffix.count + 2)
    bytes.append(contentsOf: groupCollapsePrefix)
    JSONCoders.appendJSONString(itemID, to: &bytes)
    bytes.append(contentsOf: suffix)
    return Data(bytes)
}
