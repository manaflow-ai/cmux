import Testing
@testable import CmuxMobileResources

@Suite struct ExitReasonTableTests {
    @Test(arguments: [
        (MetricKitExitKind.normal, AppExitReason.clean),
        (.memoryResourceLimit, .memoryLimit),
        (.cpuResourceLimit, .cpuLimit),
        (.memoryPressure, .jetsam),
        (.badAccess, .badAccess),
        (.abnormal, .abnormal),
        (.illegalInstruction, .illegalInstruction),
        (.appWatchdog, .watchdog),
        (.suspendedWithLockedFile, .lockedFile),
        (.backgroundTaskAssertionTimeout, .backgroundTimeout),
    ])
    func eachMetricKitCounterMapsToItsReason(kind: MetricKitExitKind, reason: AppExitReason) {
        #expect(kind.reason == reason)
    }

    @Test func theTableCoversEveryCounter() {
        #expect(MetricKitExitKind.allCases.count == 10)
    }

    @Test func everyDailyExitKeyIsDistinct() {
        let keys = AppExitReason.allCases.filter(MetricKitMapper.dailyExitReasons.contains).map(MetricKitMapper.exitKey)
        #expect(Set(keys).count == keys.count)
        #expect(keys.contains("exits_normal"))
    }
}
