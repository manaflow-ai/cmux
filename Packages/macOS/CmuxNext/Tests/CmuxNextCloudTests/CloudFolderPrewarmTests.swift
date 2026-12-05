@testable import CmuxNextCloud
import Foundation
import Testing

@MainActor @Suite struct CloudFolderPrewarmTests {
    @Test func warmsPreflightSizeAndProjectionCacheAndDeduplicatesWithinCooldown() async {
        var now = ContinuousClock.now
        var preflights: [String] = []
        var prewarms: [String] = []
        var warmedSizes: [CloudChatSize] = []

        let prewarm = CloudFolderPrewarm(.init(
            preflight: { root in
                preflights.append(root)
                return .passed(bytes: 512, size: .sm, footprint: .lg)
            },
            projectPrewarm: { root in
                prewarms.append(root)
                return true
            },
            uploadRoot: { $0 },
            now: { now }
        ), cooldown: .seconds(45))

        prewarm.warm(folder: "/Users/dev/cmuxterm-hq") { warmedSizes.append($0) }
        // A second call while in flight is ignored.
        prewarm.warm(folder: "/Users/dev/cmuxterm-hq") { warmedSizes.append($0) }
        await prewarm.settled("/Users/dev/cmuxterm-hq")

        #expect(preflights == ["/Users/dev/cmuxterm-hq"])
        #expect(prewarms == ["/Users/dev/cmuxterm-hq"])
        #expect(warmedSizes == [.lg])

        // Within cooldown: skipped.
        now = now.advanced(by: .seconds(30))
        prewarm.warm(folder: "/Users/dev/cmuxterm-hq") { warmedSizes.append($0) }
        await prewarm.settled("/Users/dev/cmuxterm-hq")
        #expect(preflights.count == 1)
        #expect(prewarms.count == 1)

        // Past cooldown: runs again.
        now = now.advanced(by: .seconds(20))
        prewarm.warm(folder: "/Users/dev/cmuxterm-hq") { warmedSizes.append($0) }
        await prewarm.settled("/Users/dev/cmuxterm-hq")
        #expect(preflights.count == 2)
        #expect(prewarms.count == 2)
    }

    @Test func smallFolderDoesNotTriggerLargerSpareWarmAndResetAllowsImmediateRetry() async {
        var prewarms: [String] = []
        var warmedSizes: [CloudChatSize] = []

        let prewarm = CloudFolderPrewarm(.init(
            preflight: { _ in .passed(bytes: 1024, size: .sm, footprint: nil) },
            projectPrewarm: { root in
                prewarms.append(root)
                return true
            },
            uploadRoot: { $0 }
        ), cooldown: .seconds(60))

        prewarm.warm(folder: "/Users/dev/small-repo") { warmedSizes.append($0) }
        await prewarm.settled("/Users/dev/small-repo")
        #expect(prewarms == ["/Users/dev/small-repo"])
        #expect(warmedSizes.isEmpty)

        prewarm.reset()
        prewarm.warm(folder: "/Users/dev/small-repo") { warmedSizes.append($0) }
        await prewarm.settled("/Users/dev/small-repo")
        #expect(prewarms.count == 2)
    }

    @Test func skipsBroadOrInvalidUploadRoots() async {
        var calls = 0
        let prewarm = CloudFolderPrewarm(.init(
            preflight: { _ in calls += 1; return nil },
            projectPrewarm: { _ in calls += 1; return true },
            uploadRoot: { _ in nil }
        ))
        prewarm.warm(folder: "/")
        await prewarm.settled("/")
        #expect(calls == 0)
    }
}
