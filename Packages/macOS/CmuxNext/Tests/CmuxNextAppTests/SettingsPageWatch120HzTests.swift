@testable import CmuxNextApp
import CmuxNextMacScreen
import CmuxNextSettings
import Foundation
import Observation
import Testing

@MainActor
@Suite struct SettingsPageWatch120HzTests {
    @Observable
    fileprivate final class MockDevicesSource {
        var tick = 0
        var revision = 0
        var deviceCount = 16

        var snapshot: MockDevicesSnapshot {
            _ = tick
            return MockDevicesSnapshot(
                revision: revision,
                devices: (0..<deviceCount).map { i in
                    MockDevicesSnapshot.Device(
                        id: "dev-\(i)",
                        name: "Mac Studio \(i)",
                        role: i == 0 ? "this-mac" : "peer",
                        online: i % 3 != 0,
                        status: i % 3 != 0 ? "Online" : "Offline · seen 5m ago",
                        badges: ["screen", "control", "relay"],
                        canConnect: true
                    )
                },
                labels: (0..<46).reduce(into: [String: String]()) { $0["label_\($1)"] = "Localized copy string \($1)" }
            )
        }
    }

    fileprivate nonisolated struct MockDevicesSnapshot: Encodable, Equatable, Sendable {
        struct Device: Encodable, Equatable, Sendable {
            let id: String
            let name: String
            let role: String
            let online: Bool
            let status: String
            let badges: [String]
            let canConnect: Bool
        }
        let revision: Int
        let devices: [Device]
        let labels: [String: String]
    }

    private nonisolated static func isOnMainThread() -> Bool { Thread.isMainThread }

    @concurrent
    private static func encodeOffMain(_ value: MockDevicesSnapshot) async -> (json: JSONValue, ranOffMain: Bool) {
        let ranOffMain = !isOnMainThread()
        let json = (try? JSONValue.parse(JSONEncoder().encode(value))) ?? .null
        return (json, ranOffMain)
    }

    private nonisolated static func encodeSync(_ value: MockDevicesSnapshot) -> JSONValue {
        (try? JSONValue.parse(JSONEncoder().encode(value))) ?? .null
    }

    private static func percentiles(_ samplesNs: [Double]) -> (p50: Double, p95: Double, p99: Double, max: Double) {
        let sorted = samplesNs.sorted()
        func at(_ p: Double) -> Double {
            let idx = min(sorted.count - 1, Int(Double(sorted.count - 1) * p))
            return sorted[idx] / 1_000_000.0
        }
        return (at(0.50), at(0.95), at(0.99), (sorted.last ?? 0) / 1_000_000.0)
    }

    @Test func snapshotWatchSkipsEncodingUnchangedTicksAndEncodesOffMainActor() async {
        let source = MockDevicesSource()
        var encodeCalls = 0
        var offMainFlags: [Bool] = []
        var receivedRevisions: [Double] = []

        let sub = SettingsPageProvider.watch(
            { source.snapshot },
            encode: { snapshot in
                let result = await Self.encodeOffMain(snapshot)
                await MainActor.run {
                    encodeCalls += 1
                    offMainFlags.append(result.ranOffMain)
                }
                return result.json
            },
            onEvent: { value in
                if let rev = value["revision"]?.doubleValue {
                    receivedRevisions.append(rev)
                }
            }
        )
        defer { sub.cancel() }

        await Task.yield()
        // Trigger 5 observation invalidations whose snapshot is equal -> 0 encodes, 0 events.
        for _ in 0..<5 {
            source.tick += 1
            await Task.yield()
        }
        try? await Task.sleep(for: .milliseconds(30))
        #expect(encodeCalls == 0)
        #expect(receivedRevisions.isEmpty)

        // Now mutate actual snapshot -> encodes off MainActor and emits once.
        source.revision = 1
        for _ in 0..<40 where receivedRevisions.count < 1 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(receivedRevisions == [1])
        #expect(encodeCalls == 1)
        #expect(offMainFlags == [true])
    }

    @Test func mainActorCostDropsFromSyncJSONEncodeToEquatableDiff() {
        let source = MockDevicesSource()
        let baselineSnapshot = source.snapshot
        let clock = ContinuousClock()

        var beforeSamples: [Double] = []
        var afterUnchangedSamples: [Double] = []
        beforeSamples.reserveCapacity(120)
        afterUnchangedSamples.reserveCapacity(120)

        for _ in 0..<120 {
            let b = clock.measure {
                let s = source.snapshot
                _ = Self.encodeSync(s)
            }
            beforeSamples.append(Double(b.components.seconds) * 1e9 + Double(b.components.attoseconds) / 1e9)

            let a = clock.measure {
                let s = source.snapshot
                _ = (s != baselineSnapshot)
            }
            afterUnchangedSamples.append(Double(a.components.seconds) * 1e9 + Double(a.components.attoseconds) / 1e9)
        }

        let before = Self.percentiles(beforeSamples)
        let after = Self.percentiles(afterUnchangedSamples)
        print(String(format: "BEFORE settings_devices_watch_main_actor (sync JSON): p50=%.4f p95=%.4f p99=%.4f max=%.4f ms", before.p50, before.p95, before.p99, before.max))
        print(String(format: "AFTER  settings_devices_watch_main_actor (snapshot diff): p50=%.4f p95=%.4f p99=%.4f max=%.4f ms", after.p50, after.p95, after.p99, after.max))
        #expect(after.p95 < before.p95, "expected snapshot diff (\(after.p95) ms) faster than sync JSON (\(before.p95) ms)")
        #expect(after.p95 < 1.0, "main-actor snapshot diff p95=\(after.p95) ms")
    }
}
