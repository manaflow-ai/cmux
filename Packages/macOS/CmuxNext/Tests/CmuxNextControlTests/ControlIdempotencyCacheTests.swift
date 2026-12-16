import CmuxNextCompat
import CmuxNextSettings
import Foundation
import Testing
@testable import CmuxNextControl

/// Reference O(L) array-backed model matching the original ControlIdempotencyCache semantics
/// to verify exact behavioral equivalence across edge cases and randomized workloads.
private final class ReferenceIdempotencyCache {
    struct Entry {
        var fingerprint: ControlIdempotencyCache.Fingerprint
        var outcome: ControlIdempotencyCache.Outcome?
    }

    let limit: Int
    var entries: [String: Entry] = [:]
    var order: [String] = []

    init(limit: Int) {
        self.limit = limit
    }

    enum Result: Equatable {
        case run
        case finished(ControlIdempotencyCache.Outcome)
        case join
        case conflict
    }

    func claim(_ key: String, fingerprint: ControlIdempotencyCache.Fingerprint) -> Result {
        if let entry = entries[key] {
            guard entry.fingerprint == fingerprint else { return .conflict }
            if let outcome = entry.outcome { return .finished(outcome) }
            return .join
        }
        entries[key] = Entry(fingerprint: fingerprint)
        order.append(key)
        while order.count > limit {
            guard let index = order.firstIndex(where: { entries[$0]?.outcome != nil }) else { break }
            let evicted = order.remove(at: index)
            entries.removeValue(forKey: evicted)
        }
        return .run
    }

    func peek(_ key: String, fingerprint: ControlIdempotencyCache.Fingerprint) -> Result? {
        guard let entry = entries[key] else { return nil }
        guard entry.fingerprint == fingerprint else { return .conflict }
        if let outcome = entry.outcome { return .finished(outcome) }
        return .join
    }

    func finish(_ key: String, with outcome: ControlIdempotencyCache.Outcome) {
        guard var entry = entries[key], entry.outcome == nil else { return }
        entry.outcome = outcome
        entries[key] = entry
    }

    func forget(_ key: String) {
        order.removeAll { $0 == key }
        entries.removeValue(forKey: key)
    }

    var count: Int { entries.count }

    func hasOutcome(_ key: String) -> Bool { entries[key]?.outcome != nil }
}

private func normalize(_ claim: ControlIdempotencyCache.Claim) -> ReferenceIdempotencyCache.Result {
    switch claim {
    case .run: return .run
    case let .finished(outcome): return .finished(outcome)
    case .join: return .join
    case .conflict: return .conflict
    }
}

private func normalize(_ claim: ControlIdempotencyCache.Claim?) -> ReferenceIdempotencyCache.Result? {
    claim.map(normalize)
}

@Suite("ControlIdempotencyCache")
struct ControlIdempotencyCacheTests {
    private static func fp(_ id: String) -> ControlIdempotencyCache.Fingerprint {
        .page(method: "test.\(id)", params: [:], callerApp: nil)
    }

    @Test("Evicts oldest inserted finished entry first and preserves in-flight entries")
    func evictsOldestFinishedPreservingInFlight() {
        let cache = ControlIdempotencyCache(limit: 2)
        #expect(normalize(cache.claim("a", fingerprint: Self.fp("a"))) == .run)
        #expect(normalize(cache.claim("b", fingerprint: Self.fp("b"))) == .run)
        #expect(normalize(cache.claim("c", fingerprint: Self.fp("c"))) == .run)
        // All three are in flight: none may be evicted yet.
        #expect(cache.count == 3)

        // Finish c before a: a was inserted first, so a must be evicted before c.
        cache.finish("c", with: .success(.string("c")))
        cache.finish("a", with: .success(.string("a")))
        #expect(normalize(cache.claim("d", fingerprint: Self.fp("d"))) == .run)
        // Evicts a (seq 0) and c (seq 2), keeping in-flight b and d.
        #expect(cache.count == 2)
        #expect(cache.peek("a", fingerprint: Self.fp("a")) == nil)
        #expect(cache.peek("c", fingerprint: Self.fp("c")) == nil)
        #expect(normalize(cache.peek("b", fingerprint: Self.fp("b"))) == .join)
        #expect(normalize(cache.peek("d", fingerprint: Self.fp("d"))) == .join)
    }

    @Test("Forgetting a finished key and re-claiming it never evicts the new in-flight entry")
    func forgetAndReclaimKeySafety() {
        let cache = ControlIdempotencyCache(limit: 1)
        #expect(normalize(cache.claim("k1", fingerprint: Self.fp("1"))) == .run)
        cache.finish("k1", with: .success(.string("old")))
        cache.forget("k1")
        // Re-claim k1 as in-flight with a new fingerprint.
        #expect(normalize(cache.claim("k1", fingerprint: Self.fp("2"))) == .run)
        #expect(normalize(cache.claim("k2", fingerprint: Self.fp("2"))) == .run)
        // Stale heap record for old k1 must be ignored; new k1 stays in-flight.
        #expect(cache.count == 2)
        #expect(normalize(cache.peek("k1", fingerprint: Self.fp("2"))) == .join)
    }

    @Test("Joiners wake on finish and receive nil on forget")
    func joinersReceiveOutcomeOrNilOnForget() async {
        let cache = ControlIdempotencyCache(limit: 4)
        #expect(normalize(cache.claim("ok", fingerprint: Self.fp("ok"))) == .run)
        guard case let .join(joinOk) = cache.claim("ok", fingerprint: Self.fp("ok")) else {
            Issue.record("expected join for ok")
            return
        }
        async let okOutcome = joinOk.outcome()
        await Task.yield()
        cache.finish("ok", with: .success(.string("done")))
        let resolvedOk = await okOutcome
        #expect(resolvedOk == .success(.string("done")))

        #expect(normalize(cache.claim("drop", fingerprint: Self.fp("drop"))) == .run)
        guard case let .join(joinDrop) = cache.claim("drop", fingerprint: Self.fp("drop")) else {
            Issue.record("expected join for drop")
            return
        }
        async let dropOutcome = joinDrop.outcome()
        await Task.yield()
        cache.forget("drop")
        let resolvedDrop = await dropOutcome
        #expect(resolvedDrop == nil)
    }

    @Test("Matches reference O(L) implementation across limits and randomized operations")
    func matchesReferenceAcrossRandomizedWorkload() {
        for limit in [0, 1, 4, 16] {
            let fast = ControlIdempotencyCache(limit: limit)
            let ref = ReferenceIdempotencyCache(limit: limit)
            var state: UInt64 = 0xD00D_F00D_1234_5678 ^ UInt64(limit)
            func next() -> UInt64 {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                return state >> 33
            }

            let keySpace = max(limit * 3, 12)
            for step in 0..<1_500 {
                let key = "k-\(Int(next()) % keySpace)"
                let fp = Self.fp("f-\(Int(next()) % 3)")
                switch Int(next()) % 5 {
                case 0, 1:
                    #expect(normalize(fast.claim(key, fingerprint: fp)) == ref.claim(key, fingerprint: fp))
                case 2:
                    let outcome: ControlIdempotencyCache.Outcome = .success(.string("v-\(step)"))
                    fast.finish(key, with: outcome)
                    ref.finish(key, with: outcome)
                case 3:
                    fast.forget(key)
                    ref.forget(key)
                default:
                    #expect(normalize(fast.peek(key, fingerprint: fp)) == ref.peek(key, fingerprint: fp))
                }
                #expect(fast.count == ref.count)
                #expect(fast.hasOutcome(key) == ref.hasOutcome(key))
            }
        }
    }
}
