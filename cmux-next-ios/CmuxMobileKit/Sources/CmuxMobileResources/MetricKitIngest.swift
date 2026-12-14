import CmuxTelemetryUplink
import Foundation

/// Hands MetricKit payloads to the uplink once each. MetricKit can redeliver a payload (a
/// launch after a crash, a past payload on `add`), so a payload is identified by its source and
/// time range, and the last 64 are remembered across launches.
public actor MetricKitIngest {
    static let storeKey = "metrickit-seen"
    static let remembered = 64

    private let store: any ResourceStateStore
    private let uplink: any TelemetrySubmitting
    private var seen: [String]

    public init(store: any ResourceStateStore, uplink: any TelemetrySubmitting) {
        self.store = store
        self.uplink = uplink
        seen = store.load([String].self, key: Self.storeKey) ?? []
    }

    /// Submits the snapshot's records. Returns how many; 0 for a payload already delivered.
    @discardableResult
    public func ingest(_ snapshot: MetricKitSnapshot) -> Int {
        let identity = snapshot.identity
        guard !seen.contains(identity) else { return 0 }
        seen.append(identity)
        if seen.count > Self.remembered { seen.removeFirst(seen.count - Self.remembered) }
        store.save(seen, key: Self.storeKey)
        let records = MetricKitMapper.records(for: snapshot)
        for record in records { uplink.submit(record) }
        return records.count
    }
}
