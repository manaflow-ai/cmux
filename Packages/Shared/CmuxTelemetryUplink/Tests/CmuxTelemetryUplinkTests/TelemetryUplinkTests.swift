import Foundation
import Testing
@testable import CmuxTelemetryUplink

@Suite struct TelemetryUplinkTests {
    // MARK: Sending

    @Test func aFlushSendsOneBatchWithTheClientBlock() async throws {
        let rig = Rig.make()
        rig.uplink.submit(record(.launch, fields: ["ttu_ms": .number(840)]))
        await rig.uplink.flush()
        let sent = try #require(rig.uploader.sent.first)
        #expect(rig.uploader.sent.count == 1)
        #expect(sent.json["version"] as? Int == 1)
        #expect(sent.client["install_id"] as? String == Rig.installID.uuidString)
        #expect(sent.client["channel"] as? String == "nightly")
        #expect(sent.client["config"] as? String == "TestFlight")
        #expect(sent.records.count == 1)
        #expect(sent.records.first?["kind"] as? String == "launch")
        #expect(await rig.uplink.pending().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: rig.file.path))
    }

    @Test func manyRecordsGoOutInBatchesOfAtMostOneHundred() async {
        let rig = Rig.make(flushBytes: 10_000_000)
        // A full batch (100 records) goes at once, so how the 250 split depends on how fast they arrive;
        // what matters is that none exceeds the limit and every record goes out once, in order.
        let submitted = (0..<250).map { record(.launch, fields: ["n": .number(Double($0))]) }
        for item in submitted { rig.uplink.submit(item) }
        await rig.uplink.flush()
        let ids = rig.uploader.sent.flatMap { $0.records.compactMap { $0["id"] as? String } }
        #expect(ids.count == 250)
        #expect(Set(ids) == Set(submitted.map(\.id.uuidString)))
        #expect(rig.uploader.sent.allSatisfy { $0.records.count <= 100 })
        #expect(rig.uploader.sent.count >= 3)
        #expect(rig.uploader.sent.allSatisfy { $0.body.count <= TelemetryOutbox.maxBatchBytes })
    }

    @Test func signedOutSendsAnonymouslyAndSignedInSendsTheBearer() async {
        let rig = Rig.make()
        rig.uplink.submit(record())
        await rig.uplink.flush()
        rig.uplink.setAccount(isSignedIn: true, isTeam: false)
        rig.uplink.submit(record())
        // The account reaches the engine on its own hop; the next flush sees it.
        _ = await eventually { true }
        await rig.uplink.flush()
        let flags = rig.uploader.sent.map(\.authenticated)
        #expect(flags.first == false)
        #expect(flags.count == 2)
        #expect(flags.last == true)
    }

    @Test func aRefusedBatchIsDroppedAndNeverRetried() async {
        let rig = Rig.make()
        rig.uploader.script(.refused)
        rig.uplink.submit(record())
        await rig.uplink.flush()
        #expect(rig.uploader.sent.count == 1)
        #expect(await rig.uplink.pending().isEmpty)
        await rig.uplink.flush()
        #expect(rig.uploader.sent.count == 1)
    }

    @Test func recordsTheServiceRejectedAreDroppedWithTheBatch() async {
        let rig = Rig.make()
        rig.uploader.script(.accepted(rejected: 1))
        rig.uplink.submit(record())
        rig.uplink.submit(record())
        await rig.uplink.flush()
        #expect(await rig.uplink.pending().isEmpty)
    }

    @Test func aRetriedBatchWaitsOutTheBackoffAndThenGoesAgain() async {
        let rig = Rig.make()
        rig.uploader.script(.retry, .retry)
        rig.uplink.submit(record())
        await rig.uplink.flush()
        #expect(rig.uploader.sent.count == 1)
        #expect(await rig.uplink.pending().count == 1)
        // Inside the 5 s wait nothing is sent.
        rig.now.advance(4)
        await rig.uplink.flush()
        #expect(rig.uploader.sent.count == 1)
        // After it the batch goes again, fails again, and the next wait is 30 s.
        rig.now.advance(2)
        await rig.uplink.flush()
        #expect(rig.uploader.sent.count == 2)
        rig.now.advance(29)
        await rig.uplink.flush()
        #expect(rig.uploader.sent.count == 2)
        rig.now.advance(2)
        await rig.uplink.flush()
        #expect(rig.uploader.sent.count == 3)
        #expect(await rig.uplink.pending().isEmpty)
    }

    // MARK: Disk

    @Test func theOutboxSurvivesAKillAndGoesOutAfterRelaunch() async {
        let rig = Rig.make()
        rig.uploader.script(.retry)
        rig.uplink.submit(record(.launch, fields: ["ttu_ms": .number(1)]))
        rig.uplink.submit(record(.launch, fields: ["ttu_ms": .number(2)]))
        await rig.uplink.flush()
        #expect(FileManager.default.fileExists(atPath: rig.file.path))
        let sentIDs = rig.uploader.sent.first?.records.compactMap { $0["id"] as? String }

        // The process dies; a new one starts over the same file. Its backoff starts over too.
        let next = rig.relaunch()
        #expect(await next.uplink.pending().count == 2)
        await next.uplink.flush()
        #expect(next.uploader.sent.first?.records.compactMap { $0["id"] as? String } == sentIDs)
        #expect(await next.uplink.pending().isEmpty)
    }

    @Test func enteringTheBackgroundWritesTheOutboxAndStartsNoTimer() async {
        let rig = Rig.make()
        await rig.uplink.becameActiveAndWait()
        rig.uploader.script(.retry)
        rig.uplink.submit(record())
        #expect(await eventually { rig.clock.sleeperCount == 1 })
        await rig.uplink.enteredBackground()
        // The debounce and the backoff wait are both cancelled.
        #expect(await eventually { rig.clock.sleeperCount == 0 })
        #expect(FileManager.default.fileExists(atPath: rig.file.path))
        rig.uplink.submit(record())
        #expect(await rig.uplink.pending().count == 2)
        #expect(rig.clock.sleeperCount == 0)
    }

    // MARK: Triggers

    @Test func recordsGoOutAFewSecondsAfterTheyArriveWhileInFront() async {
        let rig = Rig.make()
        await rig.uplink.becameActiveAndWait()
        rig.uplink.submit(record())
        #expect(await eventually { rig.clock.sleeperCount == 1 })
        #expect(rig.uploader.sent.isEmpty)
        rig.clock.advance(by: .seconds(3))
        #expect(await eventually { rig.uploader.sent.count == 1 })
    }

    @Test func comingToTheFrontSendsWhatWaits() async {
        let rig = Rig.make()
        rig.uplink.submit(record())
        _ = await rig.uplink.pending()
        #expect(rig.uploader.sent.isEmpty)
        await rig.uplink.becameActiveAndWait()
        #expect(rig.uploader.sent.count == 1)
    }

    @Test func aBackgroundEntrySendsWhatIsDue() async {
        let rig = Rig.make()
        rig.uplink.submit(record())
        await rig.uplink.enteredBackground()
        #expect(rig.uploader.sent.count == 1)
    }

    @Test func aBigOutboxGoesOutAtOnceEvenInTheBackground() async {
        let rig = Rig.make(flushBytes: 2_000)
        for _ in 0..<20 { rig.uplink.submit(record(.launch, fields: ["pad": .code(String(repeating: "x", count: 100))])) }
        _ = await rig.uplink.pending()
        #expect(await eventually { !rig.uploader.sent.isEmpty })
        #expect(rig.clock.sleeperCount == 0)
    }

    @Test func aFailedSendInFrontArmsTheBackoffTimerAndRetriesWhenItFires() async {
        let rig = Rig.make()
        await rig.uplink.becameActiveAndWait()
        rig.uploader.script(.retry)
        rig.uplink.submit(record())
        #expect(await eventually { rig.clock.sleeperCount == 1 })
        rig.clock.advance(by: .seconds(3))
        #expect(await eventually { rig.uploader.sent.count == 1 })
        // The 5 s wait is a timer now.
        #expect(await eventually { rig.clock.sleeperCount == 1 })
        rig.now.advance(5)
        rig.clock.advance(by: .seconds(5))
        #expect(await eventually { rig.uploader.sent.count == 2 })
    }

    @Test func lowDataAndLowPowerModesDeferTheSendButNotTheCollection() async {
        let rig = Rig.make()
        rig.conditions.value = TelemetryConditions(isConstrained: true, isLowPower: false)
        rig.uplink.submit(record())
        await rig.uplink.flush()
        #expect(rig.uploader.sent.isEmpty)
        #expect(await rig.uplink.pending().count == 1)
        rig.conditions.value = .normal
        await rig.uplink.flush()
        #expect(rig.uploader.sent.count == 1)
    }

    @Test func aLargeOutboxGoesOutEvenOnLowPower() async {
        let rig = Rig.make(flushBytes: 100_000_000)
        rig.conditions.value = TelemetryConditions(isConstrained: false, isLowPower: true)
        let pad = String(repeating: "x", count: 1_000)
        for _ in 0..<(TelemetryConditions.largeOutboxBytes / 1_000 + 20) { rig.uplink.submit(record(.launch, fields: ["pad": .code(pad)])) }
        await rig.uplink.flush()
        #expect(!rig.uploader.sent.isEmpty)
    }

    // MARK: Policy

    @Test func anAppStoreBuildDropsAtOnceUntilThePersonShares() async {
        let rig = Rig.make(config: "AppStore")
        rig.uplink.submit(record())
        #expect(rig.uplink.drain().isEmpty)
        #expect(!rig.uplink.isCollecting)
        await rig.uplink.flush()
        #expect(rig.uploader.sent.isEmpty)

        rig.appStoreShares.value = true
        rig.uplink.reevaluate()
        rig.uplink.submit(record())
        await rig.uplink.flush()
        #expect(rig.uploader.sent.count == 1)
    }

    @Test func turningSharingOffClearsTheOutboxAndItsFile() async {
        let rig = Rig.make(config: "AppStore", appStoreShares: true)
        rig.uploader.script(.retry)
        rig.uplink.submit(record())
        await rig.uplink.flush()
        #expect(await rig.uplink.pending().count == 1)
        #expect(FileManager.default.fileExists(atPath: rig.file.path))

        rig.appStoreShares.value = false
        rig.uplink.reevaluate()
        #expect(await eventually { !FileManager.default.fileExists(atPath: rig.file.path) })
        #expect(await rig.uplink.pending().isEmpty)
        rig.uplink.submit(record())
        #expect(await rig.uplink.pending().isEmpty)
    }

    @Test func theTeamAccountTurnsAnAppStoreBuildOn() async {
        let rig = Rig.make(config: "AppStore")
        rig.uplink.setAccount(isSignedIn: true, isTeam: true)
        rig.uplink.submit(record())
        await rig.uplink.flush()
        #expect(rig.uploader.sent.count == 1)
    }

    @Test func aDebugBuildSendsOnlyWithTheDeveloperSwitch() async {
        let rig = Rig.make(config: "Debug")
        rig.uplink.setAccount(isSignedIn: true, isTeam: true)
        rig.uplink.submit(record())
        await rig.uplink.flush()
        #expect(rig.uploader.sent.isEmpty)
        rig.developerSwitch.value = true
        rig.uplink.reevaluate()
        rig.uplink.submit(record())
        await rig.uplink.flush()
        #expect(rig.uploader.sent.count == 1)
        #expect(rig.uploader.sent.first?.client["channel"] as? String == "dev")
    }

    @Test func thePreferenceNotificationReReadsThePolicy() async {
        let rig = Rig.make(config: "AppStore")
        rig.appStoreShares.value = true
        NotificationCenter.default.post(name: TelemetryPreference.didChange, object: nil)
        #expect(await eventually { rig.uplink.isCollecting })
    }

    // MARK: Kill switch and sample dial

    @Test func theKillSwitchStopsCollectionAndClearsTheOutbox() async {
        let rig = Rig.make()
        rig.uploader.script(.retry)
        rig.uplink.submit(record())
        await rig.uplink.flush()
        #expect(await rig.uplink.pending().count == 1)

        rig.uploader.setPolicy(TelemetryRemotePolicy(enabled: false, sampleEvery: 1))
        await rig.uplink.becameActiveAndWait()
        #expect(!rig.uplink.isCollecting)
        #expect(await rig.uplink.pending().isEmpty)
        rig.uplink.submit(record())
        #expect(await rig.uplink.pending().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: rig.file.path))
    }

    @Test func theDialIsReadOncePerForegroundAndNotMoreThanEveryFifteenMinutes() async {
        let rig = Rig.make()
        rig.uploader.setPolicy(.default)
        await rig.uplink.becameActiveAndWait()
        await rig.uplink.becameActiveAndWait()
        #expect(rig.uploader.policyFetches == 1)
        rig.now.advance(16 * 60)
        await rig.uplink.becameActiveAndWait()
        #expect(rig.uploader.policyFetches == 2)
    }

    @Test func aMissingPolicyLeavesTheDefaultOn() async {
        let rig = Rig.make()
        rig.uploader.setPolicy(nil)
        await rig.uplink.becameActiveAndWait()
        #expect(rig.uplink.isCollecting)
    }

    @Test func theKillSwitchCanComeBackOn() async {
        let rig = Rig.make()
        rig.uploader.setPolicy(TelemetryRemotePolicy(enabled: false, sampleEvery: 1))
        await rig.uplink.becameActiveAndWait()
        #expect(!rig.uplink.isCollecting)
        rig.uploader.setPolicy(.default)
        rig.now.advance(16 * 60)
        await rig.uplink.becameActiveAndWait()
        #expect(rig.uplink.isCollecting)
        rig.uplink.submit(record())
        #expect(await rig.uplink.pending().count == 1)
    }

    @Test func theSampleDialThinsNonFailureLinkEventsOnly() async {
        let rig = Rig.make()
        rig.uploader.setPolicy(TelemetryRemotePolicy(enabled: true, sampleEvery: 4))
        await rig.uplink.becameActiveAndWait()
        let ok: [String: TelemetryRecord.Field] = ["outcome": .code("success"), "sample_rate": .number(2)]
        for _ in 0..<8 { rig.uplink.submit(record(.linkEvent, fields: ok)) }
        for _ in 0..<3 { rig.uplink.submit(record(.linkEvent, fields: ["outcome": .code("failure")])) }
        for _ in 0..<3 { rig.uplink.submit(record(.launch)) }
        let kept = await rig.uplink.pending()
        let successes = kept.filter { $0.kind == .linkEvent && $0.fields["outcome"] == .code("success") }
        #expect(successes.count == 2)
        // Each kept success stands for four times what it stood for.
        #expect(successes.allSatisfy { $0.fields["sample_rate"] == .number(8) })
        #expect(kept.filter { $0.fields["outcome"] == .code("failure") }.count == 3)
        #expect(kept.filter { $0.kind == .launch }.count == 3)
    }

    // MARK: Before the start

    @Test func recordsBeforeTheStartWaitAndMoveIntoTheOutbox() async {
        let uplink = TelemetryUplink()
        uplink.submit(record(.launch))
        #expect(uplink.diagnosticCode.isEmpty)
        uplink.start(Rig.configuration())
        #expect(await uplink.pending().count == 1)
        #expect(uplink.diagnosticCode == "ABCD-1234")
    }

    @Test func aPolicyOffAtTheStartDropsWhatWaited() async {
        let uplink = TelemetryUplink()
        uplink.submit(record(.launch))
        uplink.start(Rig.configuration(config: "AppStore"))
        #expect(uplink.drain().isEmpty)
        #expect(await uplink.pending().isEmpty)
    }
}
