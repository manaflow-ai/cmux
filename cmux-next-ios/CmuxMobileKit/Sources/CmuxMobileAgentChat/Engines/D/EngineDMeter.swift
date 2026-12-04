#if os(iOS)
import QuartzCore

/// Engine D's own account of its main-thread work, for the bench (`ChatBenchProbe.benchCounters`):
/// per section, how often it ran (`.n`), its total milliseconds (`.ms`) and how many runs took over
/// 50 ms (`.over50`, the bench's main-block bar). Sections nest (a layout pass includes the cards it
/// measured), so the totals overlap.
@MainActor
final class EngineDMeter {
    private(set) var values: [String: Double] = [:]

    func begin() -> CFTimeInterval { CACurrentMediaTime() }

    func end(_ name: String, _ start: CFTimeInterval) {
        let ms = (CACurrentMediaTime() - start) * 1000
        values[name + ".n", default: 0] += 1
        values[name + ".ms", default: 0] += ms
        if ms > 50 { values[name + ".over50", default: 0] += 1 }
    }

    func count(_ name: String, _ amount: Double = 1) { values[name, default: 0] += amount }
}
#endif
