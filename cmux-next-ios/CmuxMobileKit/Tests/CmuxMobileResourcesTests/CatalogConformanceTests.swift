import CmuxTelemetryUplink
import Foundation
import Testing
@testable import CmuxMobileResources

/// Every key a record of ours carries is in its kind's catalog, with the catalog's type and
/// vocabulary (cmux-next-ios/contract/telemetry/<kind>.json), which the backend enforces.
@Suite struct CatalogConformanceTests {
    struct Catalog: Decodable {
        struct Field: Decodable {
            var type: String
            var values: [String]?
            var max: Double?
        }
        var fields: [String: Field]
    }

    static func catalog(_ name: String) throws -> Catalog {
        // .../cmux-next-ios/CmuxMobileKit/Tests/CmuxMobileResourcesTests/<this file>
        let root = URL(fileURLWithPath: CheckoutPath.of(#filePath)).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("contract/telemetry/\(name).json"))
        return try JSONDecoder().decode(Catalog.self, from: data)
    }

    static func check(_ record: TelemetryRecord, against catalog: Catalog) {
        for (key, field) in record.fields {
            guard let spec = catalog.fields[key] else {
                Issue.record("\(record.kind.rawValue): \(key) is not in the catalog")
                continue
            }
            switch field {
            case .number(let value):
                #expect(spec.type == "number", "\(key) is a number")
                #expect(value.isFinite && value >= 0, "\(key) is finite and not negative")
                if let max = spec.max { #expect(value <= max, "\(key) is at most \(max)") }
            case .flag: #expect(spec.type == "flag", "\(key) is a flag")
            case .histogram: #expect(spec.type == "histogram", "\(key) is a histogram")
            case .code(let value):
                #expect(spec.type == "code", "\(key) is a code")
                if let values = spec.values { #expect(values.contains(value), "\(key)=\(value) is in the vocabulary") }
                #expect(TelemetryRecord.Field.safeCode(value) == .code(value), "\(key) is one safe word")
            }
        }
    }

    @Test func metricKitRecordsConform() throws {
        let daily = try Self.catalog("metrickit_daily")
        let exit = try Self.catalog("app_exit")
        let records = MetricKitMapper.records(for: Fixtures.fullSnapshot)
        #expect(!records.isEmpty)
        for record in records { Self.check(record, against: record.kind == .metricKitDaily ? daily : exit) }
    }

    @Test func sentinelRecordsConformForEveryReason() throws {
        let exit = try Self.catalog("app_exit")
        for reason in [AppExitReason.clean, .appUpdate, .osUpdate, .unknownUnclean] {
            for foreground in [true, false] {
                let record = PreviousRun(reason: reason, wasForeground: foreground, runtimeS: 90, build: "450", version: "1.2.0")
                    .record(at: Fixtures.begin)
                Self.check(record, against: exit)
            }
        }
    }

    @Test func everyExitReasonIsInTheCatalogVocabulary() throws {
        let values = try #require(Self.catalog("app_exit").fields["reason"]?.values)
        for reason in AppExitReason.allCases { #expect(values.contains(reason.rawValue), "\(reason.rawValue)") }
    }

    @Test func everyDailyExitKeyIsInTheCatalog() throws {
        let fields = try Self.catalog("metrickit_daily").fields
        for reason in MetricKitMapper.dailyExitReasons { #expect(fields[MetricKitMapper.exitKey(reason)] != nil, "\(reason.rawValue)") }
    }

    @Test func resourceWindowsConformWithEveryFieldPresent() throws {
        let catalog = try Self.catalog("resource_window")
        var aggregator = ResourceWindowAggregator()
        aggregator.enterForeground(ResourceSample(uptimeS: 0, footprintMB: 220.04, availMB: 1_800, thermal: .fair, lowPower: true,
                                                  diskFreeMB: 20_480, memoryWarnings: 0, cpuTimeS: 0))
        let closing = aggregator.enterBackground(
            ResourceSample(uptimeS: 60, footprintMB: 260, availMB: 1_700, thermal: .serious, lowPower: false,
                           diskFreeMB: 20_400, memoryWarnings: 1, cpuTimeS: 6),
            now: Fixtures.begin
        )
        let record = try #require(closing)
        Self.check(record, against: catalog)
        #expect(Set(record.fields.keys) == ["foreground_ms", "footprint_mb_max", "footprint_mb_p50", "avail_mb_min", "mem_warnings",
                                            "thermal_worst", "low_power", "disk_free_mb", "cpu_pct_avg"])
        // `hangs` and `hang_ms_max` stay in the catalog, unsent: nothing measures them signal-free.
        #expect(record.fields["hangs"] == nil && record.fields["hang_ms_max"] == nil)
    }

    @Test func aWindowForeverAllowsTheCatalogMaximumOfADay() throws {
        let catalog = try Self.catalog("resource_window")
        #expect(catalog.fields["foreground_ms"]?.max == 86_400_000)
        #expect(ResourceWindowAggregator.windowSeconds * 1000 <= 86_400_000)
    }
}
