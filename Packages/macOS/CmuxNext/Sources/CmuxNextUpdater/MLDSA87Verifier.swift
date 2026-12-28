public import Foundation

/// NIST FIPS 204 ML-DSA-87 signature verifier (CMUX-2531).
///
/// Pure Swift implementation with zero external dependencies so macOS Sparkle
/// archive signatures (`ArchiveSignature`) can verify hybrid Ed25519 + ML-DSA-87
/// envelopes natively without modifying `Package.swift` or waiting on FFI releases.
///
/// Hot path uses zero-copy `Data.withUnsafeBytes`, stack-allocated scratchpads,
/// in-place Montgomery NTT / inverse NTT, streaming `RejNTTPoly` row-by-row MAC
/// (no 56-polynomial `A` matrix allocation), and sparse hint validation.
public nonisolated struct MLDSA87Verifier: Sendable {
    public init() {}

    public static let publicKeySize = 2592
    public static let signatureSize = 4627

    private static let q: Int32 = 8_380_417
    private static let qInv: Int32 = 58_728_449 // q * qInv ≡ 1 (mod 2^32)
    private static let invNMontSq: Int64 = 41_978 // (256^-1 * 2^64) mod q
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
    private static let barrettMu: UInt64 = 2_201_172_575_745 // floor(2^64 / 8_380_417) = 0x200801c0601

    /// Centered Montgomery twiddle factors `zetasMont[i] ≡ 1753^bitrev8(i) * 2^32 (mod q)` in `(-q/2, q/2)`.
    private static let zetasMont: [Int32] = {
        let q64 = Int64(q)
        let halfQ = q64 >> 1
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
                if (e & 1) == 1 { res = (res * b) % q64 }
                b = (b * b) % q64
                e >>= 1
            }
            var mont = (res << 32) % q64
            if mont > halfQ { mont -= q64 }
            out[i] = Int32(mont)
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
        guard publicKey.count == publicKeySize,
              signature.count == signatureSize,
              context.count <= 255
        else {
            return false
        }

        return publicKey.withUnsafeBytes { pkBuf in
            signature.withUnsafeBytes { sigBuf in
                context.withUnsafeBytes { ctxBuf in
                    message.withUnsafeBytes { msgBuf in
                        verifyRaw(pk: pkBuf, sig: sigBuf, ctx: ctxBuf, msg: msgBuf)
                    }
                }
            }
        }
    }

    private static func verifyRaw(
        pk: UnsafeRawBufferPointer,
        sig: UnsafeRawBufferPointer,
        ctx: UnsafeRawBufferPointer,
        msg: UnsafeRawBufferPointer
    ) -> Bool {
        guard let pkBase = pk.baseAddress, let sigBase = sig.baseAddress else { return false }
        let hintOffset = 64 + l * 640
        guard validateHint(sigBase.advanced(by: hintOffset)) else { return false }

        // Single stack-allocated Int32 workspace: cHat (256) + zHat (7*256) + polyA (256) + polyB (256) = 2560 Int32s.
        return withUnsafeTemporaryAllocation(of: Int32.self, capacity: (l + 3) * n) { polyMem in
            guard let polyBase = polyMem.baseAddress else { return false }
            let cHat = polyBase
            let zHat = polyBase.advanced(by: n)
            let polyA = polyBase.advanced(by: (l + 1) * n)
            let polyB = polyBase.advanced(by: (l + 2) * n)

            // Unpack z[0..<l], check ||z||_inf < gamma1 - beta, and transform to NTT in place.
            for s in 0..<l {
                let dst = zHat.advanced(by: s * n)
                if !unpackAndCheckZ(sigBase.advanced(by: 64 + s * 640), into: dst) {
                    return false
                }
                nttMont(dst)
            }

            return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 64 + 64 + k * 128 + 64) { byteMem in
                guard let byteBase = byteMem.baseAddress else { return false }
                let trPtr = byteBase
                let muPtr = byteBase.advanced(by: 64)
                let w1EncPtr = byteBase.advanced(by: 128)
                let cTildePrimePtr = byteBase.advanced(by: 128 + k * 128)

                // tr = SHAKE256(pk, 64)
                var trSponge = KeccakShakeSponge(rate: .shake256)
                trSponge.absorb(pk)
                trSponge.squeeze(into: UnsafeMutableRawBufferPointer(start: trPtr, count: 64))

                // mu = SHAKE256(tr || 0x00 || len(ctx) || ctx || msg, 64)
                var muSponge = KeccakShakeSponge(rate: .shake256)
                muSponge.absorb(UnsafeRawBufferPointer(start: trPtr, count: 64))
                muSponge.absorbByte(0x00)
                muSponge.absorbByte(UInt8(ctx.count))
                if ctx.count > 0 { muSponge.absorb(ctx) }
                if msg.count > 0 { muSponge.absorb(msg) }
                muSponge.squeeze(into: UnsafeMutableRawBufferPointer(start: muPtr, count: 64))

                // cHat = NTT(SampleInBall(cTilde))
                sampleInBall(UnsafeRawBufferPointer(start: sigBase, count: 64), into: cHat)
                nttMont(cHat)

                // Stream rows r = 0..<k: expand A[r][s] on the fly and MAC into acc[0..<256].
                withUnsafeTemporaryAllocation(of: Int64.self, capacity: n) { accMem in
                    guard let acc = accMem.baseAddress else { return }
                    let hintBase = sigBase.advanced(by: hintOffset)
                    var hintStart = 0

                    for r in 0..<k {
                        acc.initialize(repeating: 0, count: n)
                        for s in 0..<l {
                            KeccakShakeSponge.sampleUniformPolyMAC(
                                rho: pkBase, s: UInt8(s), r: UInt8(r),
                                zHat: UnsafePointer(zHat.advanced(by: s * n)),
                                acc: acc
                            )
                        }

                        // polyA = NTT(t1[r] << d)
                        unpackT1Scaled(pkBase.advanced(by: 32 + r * 320), into: polyA)
                        nttMont(polyA)

                        // polyB = montReduce(acc) - montReduce(cHat * t1Hat), adjusted into (-q, q)
                        for j in 0..<n {
                            let rAz = montReduce(acc[j])
                            let rCt1 = montReduce(Int64(cHat[j]) &* Int64(polyA[j]))
                            var diff = rAz &- rCt1
                            if diff >= q { diff &-= q }
                            else if diff <= -q { diff &+= q }
                            polyB[j] = diff
                        }

                        // polyB = InvNTT(polyB) in [0, q)
                        invNTTMont(polyB)

                        // Apply sparse hints for row r and pack w1[r] (4 bits per coefficient) directly into w1Enc.
                        let hintEnd = Int(hintBase.load(fromByteOffset: omega + r, as: UInt8.self))
                        var hCursor = hintStart
                        let rowOut = w1EncPtr.advanced(by: r * 128)
                        for pair in 0..<(n >> 1) {
                            let j0 = pair << 1
                            var h0: Int32 = 0
                            if hCursor < hintEnd && Int(hintBase.load(fromByteOffset: hCursor, as: UInt8.self)) == j0 {
                                h0 = 1
                                hCursor += 1
                            }
                            let w0 = useHintReduced(h0, polyB[j0])

                            let j1 = j0 + 1
                            var h1: Int32 = 0
                            if hCursor < hintEnd && Int(hintBase.load(fromByteOffset: hCursor, as: UInt8.self)) == j1 {
                                h1 = 1
                                hCursor += 1
                            }
                            let w1 = useHintReduced(h1, polyB[j1])
                            rowOut[pair] = UInt8(w0) | (UInt8(w1) << 4)
                        }
                        hintStart = hintEnd
                    }
                }

                // cTildePrime = SHAKE256(mu || w1Enc, 64)
                var cSponge = KeccakShakeSponge(rate: .shake256)
                cSponge.absorb(UnsafeRawBufferPointer(start: muPtr, count: 64))
                cSponge.absorb(UnsafeRawBufferPointer(start: w1EncPtr, count: k * 128))
                cSponge.squeeze(into: UnsafeMutableRawBufferPointer(start: cTildePrimePtr, count: 64))

                var diff: UInt8 = 0
                for i in 0..<64 {
                    diff |= sigBase.load(fromByteOffset: i, as: UInt8.self) ^ cTildePrimePtr[i]
                }
                return diff == 0
            }
        }
    }

    // MARK: - Modular arithmetic & Montgomery NTT

    @inline(__always)
    internal static func modQForTesting(_ a: Int64) -> Int32 { modQ(a) }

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
    private static func montReduce(_ a: Int64) -> Int32 {
        let t = Int32(truncatingIfNeeded: a) &* qInv
        return Int32(truncatingIfNeeded: (a &- Int64(t) &* Int64(q)) >> 32)
    }

    @inline(__always)
    private static func abs32(_ x: Int32) -> Int32 {
        let mask = x >> 31
        return (x ^ mask) &- mask
    }

    private static func nttMont(_ w: UnsafeMutablePointer<Int32>) {
        zetasMont.withUnsafeBufferPointer { zBuf in
            guard let zp = zBuf.baseAddress else { return }
            var m = 0
            var length = 128
            while length >= 1 {
                var start = 0
                while start < n {
                    m &+= 1
                    let z = Int64(zp[m])
                    var j = start
                    let end = start &+ length
                    while j < end {
                        let t = montReduce(z &* Int64(w[j &+ length]))
                        let a = w[j]
                        w[j &+ length] = a &- t
                        w[j] = a &+ t
                        j &+= 1
                    }
                    start &+= length << 1
                }
                length >>= 1
            }
        }
    }

    private static func invNTTMont(_ w: UnsafeMutablePointer<Int32>) {
        zetasMont.withUnsafeBufferPointer { zBuf in
            guard let zp = zBuf.baseAddress else { return }
            var m = 256
            var length = 1
            while length < n {
                var start = 0
                while start < n {
                    m &-= 1
                    let z = Int64(-zp[m])
                    var j = start
                    let end = start &+ length
                    while j < end {
                        let a = w[j]
                        let b = w[j &+ length]
                        w[j] = a &+ b
                        w[j &+ length] = montReduce(z &* Int64(a &- b))
                        j &+= 1
                    }
                    start &+= length << 1
                }
                length <<= 1
            }
        }
        for j in 0..<n {
            var v = montReduce(Int64(w[j]) &* invNMontSq)
            v &+= (v >> 31) & q
            w[j] = v
        }
    }

    @inline(__always)
    private static func useHintReduced(_ h: Int32, _ r: Int32) -> Int32 {
        var r1 = (r &+ 127) >> 7
        r1 = (r1 &* 1025 &+ (1 << 21)) >> 22
        r1 &= 15
        if h == 0 { return r1 }
        var r0 = r &- r1 &* (2 &* gamma2)
        let gt = ((q &- 1) / 2 &- r0) >> 31
        r0 &-= gt & q
        return r0 > 0 ? ((r1 &+ 1) & 15) : ((r1 &- 1) & 15)
    }

    // MARK: - Sampling & packing

    private static func sampleInBall(_ cTilde: UnsafeRawBufferPointer, into c: UnsafeMutablePointer<Int32>) {
        c.initialize(repeating: 0, count: n)
        var sponge = KeccakShakeSponge(rate: .shake256)
        sponge.absorb(cTilde)
        var signs: UInt64 = 0
        for i in 0..<8 {
            signs |= UInt64(sponge.squeezeByte()) << UInt64(i * 8)
        }
        for i in (n - tau)..<n {
            var j = Int(sponge.squeezeByte())
            while j > i {
                j = Int(sponge.squeezeByte())
            }
            c[i] = c[j]
            c[j] = (signs & 1) == 1 ? -1 : 1
            signs >>= 1
        }
    }

    private static func unpackT1Scaled(_ src: UnsafeRawPointer, into p: UnsafeMutablePointer<Int32>) {
        for i in 0..<(n >> 2) {
            let o = 5 * i
            let b0 = UInt32(src.load(fromByteOffset: o, as: UInt8.self))
            let b1 = UInt32(src.load(fromByteOffset: o + 1, as: UInt8.self))
            let b2 = UInt32(src.load(fromByteOffset: o + 2, as: UInt8.self))
            let b3 = UInt32(src.load(fromByteOffset: o + 3, as: UInt8.self))
            let b4 = UInt32(src.load(fromByteOffset: o + 4, as: UInt8.self))
            let v0 = Int32((b0 | (b1 << 8)) & 0x3FF) << d
            let v1 = Int32(((b1 >> 2) | (b2 << 6)) & 0x3FF) << d
            let v2 = Int32(((b2 >> 4) | (b3 << 4)) & 0x3FF) << d
            let v3 = Int32(((b3 >> 6) | (b4 << 2)) & 0x3FF) << d
            let base = i << 2
            p[base] = v0 >= q ? v0 &- q : v0
            p[base + 1] = v1 >= q ? v1 &- q : v1
            p[base + 2] = v2 >= q ? v2 &- q : v2
            p[base + 3] = v3 >= q ? v3 &- q : v3
        }
    }

    /// Unpacks 20-bit signed `z` coefficients centered in `[-(gamma1 - 1), gamma1]`, rejecting any
    /// coefficient with `|z_i| >= gamma1 - beta` without needing `modQ`.
    private static func unpackAndCheckZ(_ src: UnsafeRawPointer, into p: UnsafeMutablePointer<Int32>) -> Bool {
        let bound = gamma1 - beta
        for i in 0..<(n >> 1) {
            let o = 5 * i
            let s0 = UInt32(src.load(fromByteOffset: o, as: UInt8.self))
            let s1 = UInt32(src.load(fromByteOffset: o + 1, as: UInt8.self))
            let s2 = UInt32(src.load(fromByteOffset: o + 2, as: UInt8.self))
            let s3 = UInt32(src.load(fromByteOffset: o + 3, as: UInt8.self))
            let s4 = UInt32(src.load(fromByteOffset: o + 4, as: UInt8.self))
            let t0 = Int32(s0 | (s1 << 8) | ((s2 & 0x0F) << 16))
            let t1 = Int32((s2 >> 4) | (s3 << 4) | (s4 << 12))
            let z0 = gamma1 &- t0
            let z1 = gamma1 &- t1
            if abs32(z0) >= bound || abs32(z1) >= bound { return false }
            p[i << 1] = z0
            p[(i << 1) + 1] = z1
        }
        return true
    }

    private static func validateHint(_ src: UnsafeRawPointer) -> Bool {
        var idx = 0
        for r in 0..<k {
            let limit = Int(src.load(fromByteOffset: omega + r, as: UInt8.self))
            if limit < idx || limit > omega { return false }
            let first = idx
            while idx < limit {
                if idx > first &&
                    src.load(fromByteOffset: idx, as: UInt8.self) <= src.load(fromByteOffset: idx - 1, as: UInt8.self) {
                    return false
                }
                idx += 1
            }
        }
        for i in idx..<omega {
            if src.load(fromByteOffset: i, as: UInt8.self) != 0 { return false }
        }
        return true
    }
}
