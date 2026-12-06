/// FIPS 202 Keccak-f[1600] SHAKE128 / SHAKE256 sponge used by ``MLDSA87Verifier`` (CMUX-2531).
nonisolated struct KeccakShakeSponge: Sendable {
    private var state = [UInt64](repeating: 0, count: 25)
    private var buf = [UInt8](repeating: 0, count: 200)
    private let rate: Int
    private var pos = 0
    private var squeezing = false

    private static let rc: [UInt64] = [
        0x0000000000000001, 0x0000000000008082, 0x800000000000808A, 0x8000000080008000,
        0x000000000000808B, 0x0000000080000001, 0x8000000080008081, 0x8000000000008009,
        0x000000000000008A, 0x0000000000000088, 0x0000000080008009, 0x000000008000000A,
        0x000000008000808B, 0x800000000000008B, 0x8000000000008089, 0x8000000000008003,
        0x8000000000008002, 0x8000000000000080, 0x000000000000800A, 0x800000008000000A,
        0x8000000080008081, 0x8000000000008080, 0x0000000080000001, 0x8000000080008008,
    ]
    private static let rot: [Int] = [
        0, 1, 62, 28, 27, 36, 44, 6, 55, 20, 3, 10, 43, 25, 39, 41, 45, 15, 21, 8, 18, 2, 61, 56, 14,
    ]
    private static let pi: [Int] = [
        0, 10, 20, 5, 15, 16, 1, 11, 21, 6, 7, 17, 2, 12, 22, 23, 8, 18, 3, 13, 14, 24, 9, 19, 4,
    ]

    init(rateBytes: Int) {
        precondition(rateBytes > 0 && rateBytes < 200, "invalid Keccak sponge rate")
        self.rate = rateBytes
    }

    mutating func absorb(_ data: [UInt8]) {
        precondition(!squeezing, "cannot absorb into Keccak sponge after squeezing")
        for b in data {
            buf[pos] ^= b
            pos += 1
            if pos == rate {
                permute()
                pos = 0
            }
        }
    }

    mutating func squeeze(count: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: count)
        for i in 0..<count { out[i] = squeezeByte() }
        return out
    }

    mutating func squeezeByte() -> UInt8 {
        if !squeezing {
            buf[pos] ^= 0x1F // SHAKE domain separation
            buf[rate - 1] ^= 0x80
            permute()
            pos = 0
            squeezing = true
        }
        if pos == rate {
            permute()
            pos = 0
        }
        let b = buf[pos]
        pos += 1
        return b
    }

    private mutating func permute() {
        for i in 0..<25 {
            let o = i * 8
            let lane = UInt64(buf[o]) | (UInt64(buf[o + 1]) << 8) | (UInt64(buf[o + 2]) << 16)
                | (UInt64(buf[o + 3]) << 24) | (UInt64(buf[o + 4]) << 32) | (UInt64(buf[o + 5]) << 40)
                | (UInt64(buf[o + 6]) << 48) | (UInt64(buf[o + 7]) << 56)
            state[i] = lane
        }
        var c = [UInt64](repeating: 0, count: 5)
        var b = [UInt64](repeating: 0, count: 25)
        for round in 0..<24 {
            for x in 0..<5 {
                c[x] = state[x] ^ state[x + 5] ^ state[x + 10] ^ state[x + 15] ^ state[x + 20]
            }
            for x in 0..<5 {
                let prev = c[(x + 4) % 5]
                let next = c[(x + 1) % 5]
                let d = prev ^ ((next << 1) | (next >> 63))
                for y in stride(from: 0, to: 25, by: 5) { state[x + y] ^= d }
            }
            for i in 0..<25 {
                let r = Self.rot[i]
                let v = state[i]
                b[Self.pi[i]] = r == 0 ? v : ((v << r) | (v >> (64 - r)))
            }
            for y in stride(from: 0, to: 25, by: 5) {
                for x in 0..<5 {
                    state[y + x] = b[y + x] ^ (~b[y + ((x + 1) % 5)] & b[y + ((x + 2) % 5)])
                }
            }
            state[0] ^= Self.rc[round]
        }
        for i in 0..<25 {
            let o = i * 8
            let lane = state[i]
            buf[o] = UInt8(truncatingIfNeeded: lane)
            buf[o + 1] = UInt8(truncatingIfNeeded: lane >> 8)
            buf[o + 2] = UInt8(truncatingIfNeeded: lane >> 16)
            buf[o + 3] = UInt8(truncatingIfNeeded: lane >> 24)
            buf[o + 4] = UInt8(truncatingIfNeeded: lane >> 32)
            buf[o + 5] = UInt8(truncatingIfNeeded: lane >> 40)
            buf[o + 6] = UInt8(truncatingIfNeeded: lane >> 48)
            buf[o + 7] = UInt8(truncatingIfNeeded: lane >> 56)
        }
    }
}
