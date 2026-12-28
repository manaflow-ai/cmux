import CmuxNextCompat
import Foundation

private nonisolated let chromiumNodesOpen = Array(#"{"nodes":["#.utf8)
private nonisolated let chromiumIDKey = Array(#"{"id":"#.utf8)
private nonisolated let chromiumParentKey = Array(#","parent":"#.utf8)
private nonisolated let chromiumKindFolderKey = Array(#","kind":"folder","title":"#.utf8)
private nonisolated let chromiumKindURLKey = Array(#","kind":"url","title":"#.utf8)
private nonisolated let chromiumAddedMsKey = Array(#","added_ms":"#.utf8)
private nonisolated let chromiumURLKey = Array(#","url":"#.utf8)

extension BookmarkTree {
    /// `bm_<32 hex>` as a lowercase UUID; roots unchanged.
    public nonisolated static func chromiumID(_ id: String) -> String {
        guard BookmarkID.isValid(id) else { return id }
        let utf8 = id.utf8
        var out: [UInt8] = []
        out.reserveCapacity(36)
        var index = utf8.index(utf8.startIndex, offsetBy: 3)
        for pos in 0..<32 {
            if pos == 8 || pos == 12 || pos == 16 || pos == 20 { out.append(0x2D) }
            out.append(utf8[index])
            index = utf8.index(after: index)
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// `{"nodes": [...]}` in the tree's preorder, encoded directly into one UTF-8 buffer.
    public nonisolated func chromiumSyncJSON() -> String {
        let items = ordered
        var bytes: [UInt8] = []
        bytes.reserveCapacity(items.count * 160 + 16)
        bytes.append(contentsOf: chromiumNodesOpen)
        for (index, node) in items.enumerated() {
            if index > 0 { bytes.append(0x2C) }
            bytes.append(contentsOf: chromiumIDKey)
            Self.appendChromiumID(node.id, to: &bytes)
            bytes.append(contentsOf: chromiumParentKey)
            Self.appendChromiumID(node.parent, to: &bytes)
            bytes.append(contentsOf: node.isFolder ? chromiumKindFolderKey : chromiumKindURLKey)
            JSONCoders.appendJSONString(node.title, to: &bytes)
            bytes.append(contentsOf: chromiumAddedMsKey)
            bytes.append(contentsOf: String(BookmarkTime.ms(node.created)).utf8)
            if let url = node.url {
                bytes.append(contentsOf: chromiumURLKey)
                JSONCoders.appendJSONString(url.absoluteString, to: &bytes)
            }
            bytes.append(0x7D)
        }
        bytes.append(0x5D)
        bytes.append(0x7D)
        return String(decoding: bytes, as: UTF8.self)
    }

    private nonisolated static func appendChromiumID(_ id: String, to bytes: inout [UInt8]) {
        guard BookmarkID.isValid(id) else {
            JSONCoders.appendJSONString(id, to: &bytes)
            return
        }
        let utf8 = id.utf8
        var index = utf8.index(utf8.startIndex, offsetBy: 3)
        bytes.append(0x22)
        for pos in 0..<32 {
            if pos == 8 || pos == 12 || pos == 16 || pos == 20 { bytes.append(0x2D) }
            bytes.append(utf8[index])
            index = utf8.index(after: index)
        }
        bytes.append(0x22)
    }
}
