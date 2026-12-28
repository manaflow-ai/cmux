/// FIPS 202 Keccak-f[1600] SHAKE128 / SHAKE256 sponge used by ``MLDSA87Verifier`` (CMUX-2531).
///
/// Stores the 25-lane (200-byte) sponge state inline with zero heap allocations and runs an
/// unrolled register-resident Keccak-f[1600] permutation directly on little-endian lanes.
nonisolated struct KeccakShakeSponge: Sendable {
    typealias StateTuple = (
        UInt64, UInt64, UInt64, UInt64, UInt64,
        UInt64, UInt64, UInt64, UInt64, UInt64,
        UInt64, UInt64, UInt64, UInt64, UInt64,
        UInt64, UInt64, UInt64, UInt64, UInt64,
        UInt64, UInt64, UInt64, UInt64, UInt64
    )

    private var state: StateTuple = (
        0, 0, 0, 0, 0,
        0, 0, 0, 0, 0,
        0, 0, 0, 0, 0,
        0, 0, 0, 0, 0,
        0, 0, 0, 0, 0
    )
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

    enum Rate: Int, Sendable {
        case shake128 = 168
        case shake256 = 136
    }

    init(rate: Rate) {
        self.rate = rate.rawValue
    }

    mutating func absorb(_ data: [UInt8]) {
        data.withUnsafeBytes { absorb($0) }
    }

    mutating func absorb(_ bytes: UnsafeRawBufferPointer) {
        guard !squeezing, let src = bytes.baseAddress else { return }
        let total = bytes.count
        var offset = 0
        let rate = self.rate

        while offset < total {
            if pos == 0 && total - offset >= rate {
                let lanes = rate >> 3
                withUnsafeMutableBytes(of: &state) { raw in
                    let dst = raw.bindMemory(to: UInt64.self)
                    for i in 0..<lanes {
                        dst[i] ^= UInt64(littleEndian: src.loadUnaligned(fromByteOffset: offset + (i << 3), as: UInt64.self))
                    }
                }
                permute()
                offset += rate
                continue
            }
            let take = min(rate - pos, total - offset)
            withUnsafeMutableBytes(of: &state) { raw in
                for i in 0..<take {
                    raw[pos + i] ^= src.load(fromByteOffset: offset + i, as: UInt8.self)
                }
            }
            pos += take
            offset += take
            if pos == rate {
                permute()
                pos = 0
            }
        }
    }

    mutating func absorbByte(_ byte: UInt8) {
        guard !squeezing else { return }
        withUnsafeMutableBytes(of: &state) { raw in
            raw[pos] ^= byte
        }
        pos += 1
        if pos == rate {
            permute()
            pos = 0
        }
    }

    mutating func squeeze(into dst: UnsafeMutableRawBufferPointer) {
        guard let outBase = dst.baseAddress else { return }
        let total = dst.count
        if !squeezing { finalizeSqueeze() }
        var offset = 0
        let rate = self.rate
        while offset < total {
            if pos == rate {
                permute()
                pos = 0
            }
            let take = min(rate - pos, total - offset)
            withUnsafeBytes(of: &state) { raw in
                guard let stateBase = raw.baseAddress else { return }
                outBase.advanced(by: offset).copyMemory(from: stateBase.advanced(by: pos), byteCount: take)
            }
            pos += take
            offset += take
        }
    }

    mutating func squeeze(count: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: count)
        out.withUnsafeMutableBytes { squeeze(into: $0) }
        return out
    }

    @inline(__always)
    mutating func squeezeByte() -> UInt8 {
        if !squeezing { finalizeSqueeze() }
        if pos == rate {
            permute()
            pos = 0
        }
        let b: UInt8 = withUnsafeBytes(of: &state) { $0[pos] }
        pos += 1
        return b
    }

    /// Fused FIPS 204 `RejNTTPoly` (SHAKE128, rate 168 = 56 exact 3-byte triplets) multiply-accumulate
    /// directly into `acc[0..<256] += a_{r,s}[j] * zHat[j]`, avoiding intermediate polynomial stores/loads.
    static func sampleUniformPolyMAC(
        rho: UnsafeRawPointer,
        s: UInt8,
        r: UInt8,
        zHat: UnsafePointer<Int32>,
        acc: UnsafeMutablePointer<Int64>
    ) {
        var sponge = KeccakShakeSponge(rate: .shake128)
        sponge.state.0 = UInt64(littleEndian: rho.loadUnaligned(fromByteOffset: 0, as: UInt64.self))
        sponge.state.1 = UInt64(littleEndian: rho.loadUnaligned(fromByteOffset: 8, as: UInt64.self))
        sponge.state.2 = UInt64(littleEndian: rho.loadUnaligned(fromByteOffset: 16, as: UInt64.self))
        sponge.state.3 = UInt64(littleEndian: rho.loadUnaligned(fromByteOffset: 24, as: UInt64.self))
        // Bytes 32 = s, 33 = r, 34 = SHAKE domain sep 0x1F; byte 167 (lane 20 MSB) = 0x80.
        sponge.state.4 = UInt64(s) | (UInt64(r) << 8) | (UInt64(0x1F) << 16)
        sponge.state.20 = UInt64(0x80) << 56

        let q: Int32 = 8_380_417
        var j = 0
        while j < 256 {
            sponge.permute()
            withUnsafeBytes(of: &sponge.state) { raw in
                guard let base = raw.baseAddress else { return }
                var o = 0
                while o < 168 && j < 256 {
                    // Load 3 little-endian bytes via unaligned UInt32 (safe: o <= 165, state is 200 bytes).
                    let word = UInt32(littleEndian: base.loadUnaligned(fromByteOffset: o, as: UInt32.self))
                    let v = Int32(bitPattern: word & 0x007F_FFFF)
                    if v < q {
                        acc[j] &+= Int64(v) &* Int64(zHat[j])
                        j &+= 1
                    }
                    o &+= 3
                }
            }
        }
    }

    @inline(__always)
    private mutating func finalizeSqueeze() {
        withUnsafeMutableBytes(of: &state) { raw in
            raw[pos] ^= 0x1F // SHAKE domain separation
            raw[rate - 1] ^= 0x80
        }
        permute()
        pos = 0
        squeezing = true
    }

    private mutating func permute() {
        var (
            a00, a01, a02, a03, a04,
            a05, a06, a07, a08, a09,
            a10, a11, a12, a13, a14,
            a15, a16, a17, a18, a19,
            a20, a21, a22, a23, a24
        ) = state

        Self.rc.withUnsafeBufferPointer { rcBuf in
            guard let rcp = rcBuf.baseAddress else { return }
            for round in 0..<24 {
            // Theta
            let c0 = a00 ^ a05 ^ a10 ^ a15 ^ a20
            let c1 = a01 ^ a06 ^ a11 ^ a16 ^ a21
            let c2 = a02 ^ a07 ^ a12 ^ a17 ^ a22
            let c3 = a03 ^ a08 ^ a13 ^ a18 ^ a23
            let c4 = a04 ^ a09 ^ a14 ^ a19 ^ a24

            let d0 = c4 ^ ((c1 << 1) | (c1 >> 63))
            let d1 = c0 ^ ((c2 << 1) | (c2 >> 63))
            let d2 = c1 ^ ((c3 << 1) | (c3 >> 63))
            let d3 = c2 ^ ((c4 << 1) | (c4 >> 63))
            let d4 = c3 ^ ((c0 << 1) | (c0 >> 63))

            a00 ^= d0; a05 ^= d0; a10 ^= d0; a15 ^= d0; a20 ^= d0
            a01 ^= d1; a06 ^= d1; a11 ^= d1; a16 ^= d1; a21 ^= d1
            a02 ^= d2; a07 ^= d2; a12 ^= d2; a17 ^= d2; a22 ^= d2
            a03 ^= d3; a08 ^= d3; a13 ^= d3; a18 ^= d3; a23 ^= d3
            a04 ^= d4; a09 ^= d4; a14 ^= d4; a19 ^= d4; a24 ^= d4

            // Rho + Pi
            let b00 = a00
            let b01 = (a06 << 44) | (a06 >> 20)
            let b02 = (a12 << 43) | (a12 >> 21)
            let b03 = (a18 << 21) | (a18 >> 43)
            let b04 = (a24 << 14) | (a24 >> 50)
            let b05 = (a03 << 28) | (a03 >> 36)
            let b06 = (a09 << 20) | (a09 >> 44)
            let b07 = (a10 << 3) | (a10 >> 61)
            let b08 = (a16 << 45) | (a16 >> 19)
            let b09 = (a22 << 61) | (a22 >> 3)
            let b10 = (a01 << 1) | (a01 >> 63)
            let b11 = (a07 << 6) | (a07 >> 58)
            let b12 = (a13 << 25) | (a13 >> 39)
            let b13 = (a19 << 8) | (a19 >> 56)
            let b14 = (a20 << 18) | (a20 >> 46)
            let b15 = (a04 << 27) | (a04 >> 37)
            let b16 = (a05 << 36) | (a05 >> 28)
            let b17 = (a11 << 10) | (a11 >> 54)
            let b18 = (a17 << 15) | (a17 >> 49)
            let b19 = (a23 << 56) | (a23 >> 8)
            let b20 = (a02 << 62) | (a02 >> 2)
            let b21 = (a08 << 55) | (a08 >> 9)
            let b22 = (a14 << 39) | (a14 >> 25)
            let b23 = (a15 << 41) | (a15 >> 23)
            let b24 = (a21 << 2) | (a21 >> 62)

            // Chi + Iota
            a00 = b00 ^ (~b01 & b02) ^ rcp[round]
            a01 = b01 ^ (~b02 & b03)
            a02 = b02 ^ (~b03 & b04)
            a03 = b03 ^ (~b04 & b00)
            a04 = b04 ^ (~b00 & b01)

            a05 = b05 ^ (~b06 & b07)
            a06 = b06 ^ (~b07 & b08)
            a07 = b07 ^ (~b08 & b09)
            a08 = b08 ^ (~b09 & b05)
            a09 = b09 ^ (~b05 & b06)

            a10 = b10 ^ (~b11 & b12)
            a11 = b11 ^ (~b12 & b13)
            a12 = b12 ^ (~b13 & b14)
            a13 = b13 ^ (~b14 & b10)
            a14 = b14 ^ (~b10 & b11)

            a15 = b15 ^ (~b16 & b17)
            a16 = b16 ^ (~b17 & b18)
            a17 = b17 ^ (~b18 & b19)
            a18 = b18 ^ (~b19 & b15)
            a19 = b19 ^ (~b15 & b16)

            a20 = b20 ^ (~b21 & b22)
            a21 = b21 ^ (~b22 & b23)
            a22 = b22 ^ (~b23 & b24)
            a23 = b23 ^ (~b24 & b20)
            a24 = b24 ^ (~b20 & b21)
            }
        }

        state = (
            a00, a01, a02, a03, a04,
            a05, a06, a07, a08, a09,
            a10, a11, a12, a13, a14,
            a15, a16, a17, a18, a19,
            a20, a21, a22, a23, a24
        )
    }
}
