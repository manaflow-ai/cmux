import CCmuxHomeFFI
import CmuxNextCompat
import Foundation

/// Thin C-ABI caller for `chief_settings.upload*` rules so `CmuxNextFloating` does not depend on `CmuxNextHomeModel`.
nonisolated struct AvatarUploadRules {
    nonisolated init() {}

    private nonisolated struct CallFailed: Error {}

    static func call<In: Encodable, Out: Decodable>(_ op: String, _ input: In) throws -> Out {
        let request = try JSONCoders.encode(input)
        var out = CmuxHomeBytes(ptr: nil, len: 0)
        let status: Int32 = bridgeCall("home." + op) {
            op.withCString { opPointer in
                request.withUnsafeBytes { raw in
                    cmux_home_call(opPointer, raw.baseAddress?.assumingMemoryBound(to: UInt8.self), raw.count, &out)
                }
            }
        }
        BridgeByteMeter.record(op, sent: request.count, received: out.len)
        guard status == CMUX_HOME_OK else { throw CallFailed() }
        defer { cmux_home_bytes_free(out) }
        let reply: Data = if let pointer = out.ptr, out.len > 0 { Data(bytes: pointer, count: out.len) } else { Data() }
        return try JSONCoders.decode(Out.self, from: reply)
    }
}
