@testable import CmuxNextControl
import CmuxNextCompat
import CmuxNextSettings
import Testing

/// Named perf slots: bumped with relaxed atomics from any thread, drained into each `perf.counters` window as
/// `named` (a count or a sum as the window's delta, a max as the window's largest, then reset).
struct PerfSlotsTests {
    @Test func idsAreUniqueAndNamespaced() {
        let ids = PerfSlots().all.map(\.id)
        #expect(Set(ids).count == ids.count)
        #expect(ids.allSatisfy { $0.hasPrefix("app.") })
    }

    @Test func addSumsAcrossThreadsAndMaxKeepsTheLargest() async {
        let slots = PerfSlots()
        await withTaskGroup(of: Void.self) { group in
            for n in 1...8 {
                group.addTask {
                    for _ in 0..<1_000 { slots.linesDecoded.add() }
                    slots.lineReaders.max(UInt64(n))
                }
            }
        }
        let reading = slots.read()
        #expect(reading["app.line_transport.lines"]?.value == 8_000)
        #expect(reading["app.line_transport.readers_max"]?.value == 8)
        // A max resets at each window's edge; a count keeps its cumulative value.
        let next = slots.read()
        #expect(next["app.line_transport.readers_max"]?.value == 0)
        #expect(next["app.line_transport.lines"]?.value == 8_000)
    }

    @Test func eachWindowCarriesTheNamedDeltas() throws {
        let fake = PerfCountersTests.Fake()
        let slots = PerfSlots()
        let counters = PerfCounters(sources: fake.sources, slots: slots)
        slots.sidebarReplies.add(5)
        counters.sample()
        slots.sidebarReplies.add(3)
        slots.sidebarReplyMicros.add(1_200)
        slots.lineReaders.max(4)
        fake.values.withLock { $0.now = 10_000_000_000 }
        counters.sample()
        let named = try #require(counters.samples().last).named
        #expect(named["app.sidebar_reply.reloads"] == PerfSlots.Value(unit: "count", kind: .count, value: 3))
        #expect(named["app.sidebar_reply.us"] == PerfSlots.Value(unit: "us", kind: .sum, value: 1_200))
        #expect(named["app.line_transport.readers_max"] == PerfSlots.Value(unit: "threads", kind: .max, value: 4))
        #expect(named["app.hang_episodes.skipped"]?.value == 0)
        #expect(named.count == slots.all.count)

        let reply = try counters.json([:])
        guard case .object(let object) = reply, case .array(let samples)? = object["samples"],
              case .object(let sample)? = samples.last, case .object(let json)? = sample["named"],
              case .object(let reloads)? = json["app.sidebar_reply.reloads"] else {
            Issue.record("perf.counters answered \(reply)")
            return
        }
        #expect(reloads["unit"] == .string("count"))
        #expect(reloads["kind"] == .string("count"))
        #expect(reloads["value"] == JSONValue(3))
    }

    @Test func aCounterThatWentDownCountsFromZero() {
        let last = ["a": PerfSlots.Reading(kind: .count, unit: "count", value: 10)]
        let now = ["a": PerfSlots.Reading(kind: .count, unit: "count", value: 4)]
        #expect(PerfSlots.delta(from: last, to: now)["a"]?.value == 4)
    }
}
