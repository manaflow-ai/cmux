internal import CCmuxLayoutReducerFFI
import Foundation
import CmuxNextCompat

/// The wire of the `group_hover_summary` op of `cmux_layout_reducer_json` (the Rust structs' field names).
nonisolated enum GroupHoverSummaryWire {
    struct Member: Encodable {
        var title: String, activity: String, unread: Int, last_activity: Double?, branch: String?, ports: String?
    }
    struct Request: Encodable { var members: [Member], sections: [String], max_members: Int, now: Double }
    struct Part: Decodable { var kind: String; var count: Int }
    struct Line: Decodable {
        var line: String, parts: [Part]?, count: Int?, title: String?, age_seconds: Double?, just_now: Bool?
        var listed: String?, more: Int?
    }
    struct Block: Decodable { var section: String; var tone: String; var lines: [Line] }
    struct Reply: Decodable { var blocks: [Block] }

    /// The op's reply, or nil when Rust refuses the request.
    static func call(_ request: Request) -> Reply? {
        guard let data = try? JSONCoders.encode(request) else { return nil }
        var capacity = 4096
        for _ in 0..<2 {
            var output = [UInt8](repeating: 0, count: capacity)
            var length = 0
            let code: Int32 = data.withUnsafeBytes { bytes in
                "group_hover_summary".withCString { op in
                    output.withUnsafeMutableBytes { out in
                        cmux_layout_reducer_json(bytes.bindMemory(to: UInt8.self).baseAddress, data.count, op,
                                                 out.bindMemory(to: UInt8.self).baseAddress, out.count, &length)
                    }
                }
            }
            if code == CMUX_LAYOUT_REDUCER_ERR_BUFFER, length > capacity { capacity = length; continue }
            guard code == CMUX_LAYOUT_REDUCER_OK, length <= capacity else { return nil }
            return try? JSONCoders.decode(Reply.self, from: Data(output.prefix(length)))
        }
        return nil
    }
}
