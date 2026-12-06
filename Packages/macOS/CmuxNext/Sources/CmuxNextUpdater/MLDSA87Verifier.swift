public import Foundation

/// NIST FIPS 204 ML-DSA-87 signature verifier (CMUX-2531).
///
/// Pure Swift implementation with zero external dependencies so macOS Sparkle
/// archive signatures (`ArchiveSignature`) can verify hybrid Ed25519 + ML-DSA-87
/// envelopes natively without modifying `Package.swift` or waiting on FFI releases.
public nonisolated struct MLDSA87Verifier: Sendable {
    public init() {}

    public static let publicKeySize = 2592
    public static let signatureSize = 4627

    private static let q: Int32 = 8_380_417
    private static let n = 256
    private static let d = 13
    private static let k = 8
    private static let l = 7
    private static let eta: Int32 = 2
    private static let tau = 60
    private static let beta: Int32 = 120 // tau * eta
    private static let gamma1: Int32 = 1 << 19 // 524_288
    private static let gamma2: Int32 = (8_380_417 - 1) / 32 // 261_888
    private static let omega = 75
    private static let barrettMu: UInt64 = 2_201_172_844_577

    private static let zetas: [Int32] = {
        var out = [Int32](repeating: 0, count: 256)
        for i in 0..<256 {
            var x = UInt8(i)
            var rev = 0
            for _ in 0..<8 {
                rev = (rev << 1) | Int(x & 1)
                x >>= 1
            }
            var res: Int64 = 1
            var b: Int64 = 1753
            var e = rev
            while e > 0 {
                if (e & 1) == 1 { res = (res * b) % Int64(q) }
                b = (b * b) % Int64(q)
                e >>= 1
            }
            out[i] = Int32(res)
        }
        return out
    }()

    /// Verifies a FIPS 204 ML-DSA-87 signature over `message` with optional `context` (default empty).
    public static func verify(
        publicKey: Data,
        message: Data,
        signature: Data,
        context: Data = Data()
    ) -> Bool {
        let pk = [UInt8](publicKey)
        let sig = [UInt8](signature)
        let ctx = [UInt8](context)
        let msg = [UInt8](message)
        guard pk.count == publicKeySize, sig.count == signatureSize, ctx.count <= 255 else {
            return false
        }

        let rho = Array(pk[0..<32])
        let cTilde = Array(sig[0..<64])

        var z = [[Int32]](repeating: [], count: l)
        for s in 0..<l {
            let poly = unpackZ(sig, offset: 64 + s * 640)
            if infinityNorm(poly) >= gamma1 - beta { return false }
            z[s] = poly
        }
        guard let hint = unpackHint(sig, offset: 64 + l * 640) else { return false }

        var trSponge = ShakeSponge(rateBytes: 136)
        trSponge.absorb(pk)
        let tr = trSponge.squeeze(count: 64)

        var muSponge = ShakeSponge(rateBytes: 136)
        muSponge.absorb(tr)
        muSponge.absorb([0x00, UInt8(ctx.count)])
        muSponge.absorb(ctx)
        muSponge.absorb(msg)
        let mu = muSponge.squeeze(count: 64)

        let aHat = expandA(rho)
        let cHat = ntt(sampleInBall(cTilde))
        var zHat = [[Int32]](repeating: [], count: l)
        for s in 0..<l { zHat[s] = ntt(z[s]) }

        var w1Prime = [[Int32]](repeating: [Int32](repeating: 0, count: n), count: k)
        for r in 0..<k {
            let t1 = unpackT1(pk, offset: 32 + r * 320)
            var t1Scaled = [Int32](repeating: 0, count: n)
            for j in 0..<n { t1Scaled[j] = modQ(Int64(t1[j]) << d) }
            let ct1 = polyMulNTT(cHat, ntt(t1Scaled))
            var az = [Int32](repeating: 0, count: n)
            for s in 0..<l {
                az = polyAdd(az, polyMulNTT(aHat[r][s], zHat[s]))
            }
            let wApprox = invNTT(polySub(az, ct1))
            for j in 0..<n {
                w1Prime[r][j] = useHint(hint[r][j], wApprox[j])
            }
        }
        let w1Enc = packW1(w1Prime)

        var cSponge = ShakeSponge(rateBytes: 136)
        cSponge.absorb(mu)
        cSponge.absorb(w1Enc)
        let cTildePrime = cSponge.squeeze(count: 64)

        var diff: UInt8 = 0
        for i in 0..<64 { diff |= cTilde[i] ^ cTildePrime[i] }
        return diff == 0
    }

    // MARK: - Modular arithmetic & NTT

    @inline(__always)
    private static func modQ(_ a: Int64) -> Int32 {
        let neg = UInt64(bitPattern: a >> 63)
        let ua = (UInt64(bitPattern: a) ^ neg) &- neg
        let (hi, _) = ua.multipliedFullWidth(by: barrettMu)
        var r = Int32(truncatingIfNeeded: ua &- hi &* UInt64(q))
        r &-= q
        r &+= (r >> 31) & q
        let ur = UInt32(bitPattern: r)
        let nonZero = Int32((ur | (0 &- ur)) >> 31)
        let negMask = Int32(truncatingIfNeeded: neg) & (0 &- nonZero)
        return (r & ~negMask) | ((q &- r) & negMask)
    }

    @inline(__always)
    private static func cmodQ(_ a: Int32) -> Int32 {
        let r = modQ(Int64(a))
        let gt = ((q - 1) / 2 - r) >> 31
        return r - (gt & q)
    }

    @inline(__always)
    private static func abs32(_ x: Int32) -> Int32 {
        let mask = x >> 31
        return (x ^ mask) &- mask
    }

    private static func ntt(_ a: [Int32]) -> [Int32] {
        var w = a
        var m = 0
        var length = 128
        while length >= 1 {
            var start = 0
            while start < n {
                m += 1
                let z = Int64(zetas[m])
                for j in start..<(start + length) {
                    let t = modQ(z * Int64(w[j + length]))
                    w[j + length] = modQ(Int64(w[j]) - Int64(t))
                    w[j] = modQ(Int64(w[j]) + Int64(t))
                }
                start += 2 * length
            }
            length >>= 1
        }
        return w
    }

    private static func invNTT(_ a: [Int32]) -> [Int32] {
        var w = a
        var m = 256
        var length = 1
        while length < n {
            var start = 0
            while start < n {
                m -= 1
                let z = Int64(q - zetas[m])
                for j in start..<(start + length) {
                    let t = w[j]
                    w[j] = modQ(Int64(t) + Int64(w[j + length]))
                    w[j + length] = modQ(z * (Int64(t) - Int64(w[j + length])))
                }
                start += 2 * length
            }
            length <<= 1
        }
        let f: Int64 = 8_347_681 // 256^-1 mod q
        for j in 0..<n { w[j] = modQ(Int64(w[j]) * f) }
        return w
    }

    private static func polyAdd(_ a: [Int32], _ b: [Int32]) -> [Int32] {
        var c = [Int32](repeating: 0, count: n)
        for i in 0..<n { c[i] = modQ(Int64(a[i]) + Int64(b[i])) }
        return c
    }

    private static func polySub(_ a: [Int32], _ b: [Int32]) -> [Int32] {
        var c = [Int32](repeating: 0, count: n)
        for i in 0..<n { c[i] = modQ(Int64(a[i]) - Int64(b[i])) }
        return c
    }

    private static func polyMulNTT(_ a: [Int32], _ b: [Int32]) -> [Int32] {
        var c = [Int32](repeating: 0, count: n)
        for i in 0..<n { c[i] = modQ(Int64(a[i]) * Int64(b[i])) }
        return c
    }

    private static func decompose(_ rIn: Int32) -> (Int32, Int32) {
        let r = modQ(Int64(rIn))
        var r1 = (r + 127) >> 7
        r1 = (r1 * 1025 + (1 << 21)) >> 22
        r1 &= 15
        var r0 = r - r1 * 2 * gamma2
        let gt = ((q - 1) / 2 - r0) >> 31
        r0 -= gt & q
        return (r1, r0)
    }

    private static func useHint(_ h: Int32, _ r: Int32) -> Int32 {
        let (r1, r0) = decompose(r)
        if h == 0 { return r1 }
        return r0 > 0 ? ((r1 + 1) & 15) : ((r1 - 1) & 15)
    }

    private static func infinityNorm(_ p: [Int32]) -> Int32 {
        var maxVal: Int32 = 0
        for i in 0..<n {
            let v = abs32(cmodQ(p[i]))
            if v > maxVal { maxVal = v }
        }
        return maxVal
    }

    // MARK: - Sampling & packing

    private static func expandA(_ rho: [UInt8]) -> [[[Int32]]] {
        var a = [[[Int32]]](repeating: [[Int32]](repeating: [], count: l), count: k)
        var seed = [UInt8](repeating: 0, count: 34)
        for i in 0..<32 { seed[i] = rho[i] }
        for r in 0..<k {
            for s in 0..<l {
                seed[32] = UInt8(s)
                seed[33] = UInt8(r)
                var sponge = ShakeSponge(rateBytes: 168) // SHAKE128
                sponge.absorb(seed)
                var poly = [Int32](repeating: 0, count: n)
                var j = 0
                while j < n {
                    let b0 = Int32(sponge.squeezeByte())
                    let b1 = Int32(sponge.squeezeByte())
                    let b2 = Int32(sponge.squeezeByte() & 0x7F)
                    let v = b0 | (b1 << 8) | (b2 << 16)
                    if v < q {
                        poly[j] = v
                        j += 1
                    }
                }
                a[r][s] = poly
            }
        }
        return a
    }

    private static func sampleInBall(_ cTilde: [UInt8]) -> [Int32] {
        var sponge = ShakeSponge(rateBytes: 136) // SHAKE256
        sponge.absorb(cTilde)
        var signs: UInt64 = 0
        for i in 0..<8 {
            signs |= UInt64(sponge.squeezeByte()) << UInt64(i * 8)
        }
        var c = [Int32](repeating: 0, count: n)
        for i in (n - tau)..<n {
            var j = 0
            while true {
                let candidate = Int(sponge.squeezeByte())
                if candidate <= i {
                    j = candidate
                    break
                }
            }
            c[i] = c[j]
            c[j] = (signs & 1) == 1 ? (q - 1) : 1
            signs >>= 1
        }
        return c
    }

    private static func unpackT1(_ src: [UInt8], offset: Int) -> [Int32] {
        var p = [Int32](repeating: 0, count: n)
        for i in 0..<(n / 4) {
            let o = offset + 5 * i
            let b0 = UInt32(src[o]), b1 = UInt32(src[o + 1]), b2 = UInt32(src[o + 2])
            let b3 = UInt32(src[o + 3]), b4 = UInt32(src[o + 4])
            p[4 * i + 0] = Int32((b0 | (b1 << 8)) & 0x3FF)
            p[4 * i + 1] = Int32(((b1 >> 2) | (b2 << 6)) & 0x3FF)
            p[4 * i + 2] = Int32(((b2 >> 4) | (b3 << 4)) & 0x3FF)
            p[4 * i + 3] = Int32(((b3 >> 6) | (b4 << 2)) & 0x3FF)
        }
        return p
    }

    private static func unpackZ(_ src: [UInt8], offset: Int) -> [Int32] {
        var p = [Int32](repeating: 0, count: n)
        for i in 0..<(n / 2) {
            let o = offset + 5 * i
            let s0 = UInt32(src[o]), s1 = UInt32(src[o + 1]), s2 = UInt32(src[o + 2])
            let s3 = UInt32(src[o + 3]), s4 = UInt32(src[o + 4])
            let t0 = Int32(s0 | (s1 << 8) | ((s2 & 0x0F) << 16))
            let t1 = Int32((s2 >> 4) | (s3 << 4) | (s4 << 12))
            p[2 * i + 0] = modQ(Int64(gamma1 - t0))
            p[2 * i + 1] = modQ(Int64(gamma1 - t1))
        }
        return p
    }

    private static func unpackHint(_ src: [UInt8], offset: Int) -> [[Int32]]? {
        var h = [[Int32]](repeating: [Int32](repeating: 0, count: n), count: k)
        var idx = 0
        for r in 0..<k {
            let limit = Int(src[offset + omega + r])
            if limit < idx || limit > omega { return nil }
            let first = idx
            while idx < limit {
                if idx > first && src[offset + idx] <= src[offset + idx - 1] { return nil }
                h[r][Int(src[offset + idx])] = 1
                idx += 1
            }
        }
        for i in idx..<omega {
            if src[offset + i] != 0 { return nil }
        }
        return h
    }

    private static func packW1(_ w1: [[Int32]]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: k * 128)
        for r in 0..<k {
            let base = r * 128
            for i in 0..<(n / 2) {
                out[base + i] = UInt8(w1[r][2 * i]) | (UInt8(w1[r][2 * i + 1]) << 4)
            }
        }
        return out
    }

    // MARK: - FIPS 202 Keccak-f[1600] SHAKE128 / SHAKE256 sponge

    private struct ShakeSponge {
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

        init(rateBytes: Int) { self.rate = rateBytes }

        mutating func absorb(_ data: [UInt8]) {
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
}
