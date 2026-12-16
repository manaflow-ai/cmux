@testable import CmuxNextDesign
import Foundation
import Testing

@MainActor @Suite struct MotionPathKeyTimeSearchTests {
    @Test func orderedKeyTimesMatchLinearReference() {
        for count in [0, 1, 2, 8, 9, 25, 61, 241] {
            // Duplicated times represent stepped transitions.
            let times = (0..<count).map { CGFloat($0 / 3) / 100 }
            let binary = MotionPath.usesBinaryKeyTimeSearch(times)
            #expect(binary == (count > 8))
            for sample in -1...81 {
                for offset in [CGFloat.zero, 0.005] {
                    let progress = CGFloat(sample) / 100 + offset
                    let reference = times.firstIndex { $0 > progress }
                    #expect(MotionPath.firstKeyTime(after: progress, in: times, binary: binary) == reference)
                }
            }
        }
    }

    @Test func unusualTimesKeepLinearSemantics() {
        let descending = (0...10).reversed().map { CGFloat($0) }
        var nonfinite = (0...10).map { CGFloat($0) }
        nonfinite[4] = .nan
        for times in [descending, nonfinite] {
            #expect(!MotionPath.usesBinaryKeyTimeSearch(times))
            for progress: CGFloat in [-.infinity, -1, 0, 4, 8, 10, .infinity, .nan] {
                #expect(MotionPath.firstKeyTime(after: progress, in: times, binary: false) ==
                        times.firstIndex { $0 > progress })
            }
        }
    }

    @Test func duplicatedBoundarySkipsAllEqualTimes() {
        let times: [CGFloat] = [0, 0, 0.1, 0.2, 0.5, 0.5, 0.5, 0.7, 0.9, 1, 1]
        #expect(MotionPath.usesBinaryKeyTimeSearch(times))
        #expect(MotionPath.firstKeyTime(after: 0, in: times, binary: true) == 2)
        #expect(MotionPath.firstKeyTime(after: 0.5, in: times, binary: true) == 7)
        #expect(MotionPath.firstKeyTime(after: 1, in: times, binary: true) == nil)
        #expect(MotionPath.firstKeyTime(after: .nan, in: times, binary: true) == nil)
    }
}
