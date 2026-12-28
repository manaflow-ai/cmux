package import CmuxNextCompat
package import CmuxNextPageContract

extension HibernationSnapshots {
    /// The store's `debug.surfaces` fields.
    package var json: [String: JSONValue] {
        ["snapshots": JSONValue(count), "snapshot_bytes": JSONValue(totalBytes), "snapshot_memory_bytes": JSONValue(memoryBytes),
         "snapshot_evicted": JSONValue(evicted), "snapshot_missing": .object(missing.mapValues { JSONValue($0) })]
    }
}
