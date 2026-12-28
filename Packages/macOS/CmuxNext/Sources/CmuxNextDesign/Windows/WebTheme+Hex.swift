import CmuxTheme

nonisolated extension WebTheme {
    /// `#rrggbb`, opaque (the alpha is dropped).
    nonisolated static func hex(_ color: ThemeRGB) -> String {
        func channel(_ value: Double) -> UInt8 { UInt8(min(max(Int((value * 255).rounded()), 0), 255)) }
        func digit(_ nibble: UInt8) -> UInt8 { nibble < 10 ? 48 &+ nibble : 87 &+ nibble }
        let r = channel(color.red)
        let g = channel(color.green)
        let b = channel(color.blue)
        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 7) { buf in
            buf[0] = 35 // '#'
            buf[1] = digit(r >> 4)
            buf[2] = digit(r & 0x0F)
            buf[3] = digit(g >> 4)
            buf[4] = digit(g & 0x0F)
            buf[5] = digit(b >> 4)
            buf[6] = digit(b & 0x0F)
            return String(decoding: buf, as: UTF8.self)
        }
    }
}
